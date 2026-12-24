import CoreImage
@testable import LightsmithKit
import ImageIO
import XCTest

final class EditSettingsTests: XCTestCase {
    func testRoundTrip() throws {
        var s = EditSettings()
        s.exposure = 0.7
        s.temperature = 4300
        s.highlights = -0.5
        s.crop = .init(x: 0.1, y: 0.2, width: 0.5, height: 0.6)
        s.straighten = 2.5
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
    }

    func testMissingKeysTakeDefaults() {
        let s = EditSettings.decode(Data(#"{"version":1,"exposure":1.5}"#.utf8))
        XCTAssertEqual(s?.exposure, 1.5)
        XCTAssertEqual(s?.crop, .full)
        XCTAssertNil(s?.temperature)
    }

    func testNewerVersionIsRejected() {
        XCTAssertNil(EditSettings.decode(Data(#"{"version":99}"#.utf8)))
        XCTAssertNil(EditSettings.decode(Data("not json".utf8)))
    }

    func testUnknownStockIsANewerEdit() {
        XCTAssertNil(EditSettings.decode(Data(#"{"version":9,"stock":"made-in-a-newer-app"}"#.utf8)))
    }

    /// Version 8 and earlier open as version 9 on Standard (`docs/FILM-PLAN.md` M6): crop,
    /// straighten, white balance, noise, colour, effects, dehaze, masks, Exposure and an imported
    /// table kept; Highlights, Shadows, Whites, Blacks and built-in looks dropped; base exposure
    /// to be set again. Saving makes it a plain current-version edit.
    func testOlderEditsMigrate() throws {
        let json = #"{"version":8,"baseExposure":1.7,"exposure":0.4,"temperature":4300,"highlights":-0.6,"shadows":0.5,"#
            + #""whites":0.2,"blacks":-0.3,"smartContrast":0.4,"look":"chrome","lookAmount":0.7,"vibrance":0.3,"#
            + #""dehaze":0.2,"straighten":2,"crop":{"x":0.1,"y":0.1,"width":0.5,"height":0.5},"grain":0.3,"#
            + #""sky":{"exposure":-0.5},"noise":{"luminance":0.4,"color":0.5,"sharpness":0.3}}"#
        let s = try XCTUnwrap(EditSettings.decode(Data(json.utf8)))
        XCTAssertEqual(s.version, EditSettings.currentVersion)
        XCTAssertEqual(s.stock, StockLibrary.standardID)
        XCTAssertTrue(s.needsBaseExposure)
        XCTAssertEqual([s.highlights, s.shadows, s.whites, s.blacks], [0, 0, 0, 0])
        XCTAssertNil(s.look, "a built-in look is dropped")
        XCTAssertEqual(s.exposure, 0.4)
        XCTAssertEqual(s.temperature, 4300)
        XCTAssertEqual(s.vibrance, 0.3)
        XCTAssertEqual(s.dehaze, 0.2)
        XCTAssertEqual(s.straighten, 2)
        XCTAssertEqual(s.crop.width, 0.5)
        XCTAssertEqual(s.grain, 0.3)
        XCTAssertEqual(s[.sky].exposure, -0.5)
        XCTAssertEqual(s.noise?.luminance, 0.4)
        let saved = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertFalse(saved.needsBaseExposure, "never saved")
        let imported = try XCTUnwrap(EditSettings.decode(Data(#"{"version":8,"look":{"id":"abc","name":"Teal"}}"#.utf8)))
        XCTAssertEqual(imported.look, CustomLookRef(id: "abc", name: "Teal"), "an imported table becomes a custom stock")
        XCTAssertEqual(StockChoice(imported), .custom(CustomLookRef(id: "abc", name: "Teal")))
        // Film edits from the developer days (version 9 with a classicVersion) open as they are.
        let film = try XCTUnwrap(EditSettings.decode(Data(#"{"version":9,"classicVersion":8,"stock":"portra400","shadows":0.5}"#.utf8)))
        XCTAssertEqual(film.stock, "portra400")
        XCTAssertEqual(film.shadows, 0.5)
        XCTAssertFalse(film.needsBaseExposure)
    }

    func testClearedKeepsBaseExposure() {
        var s = EditSettings()
        s.baseExposure = 1.3
        s.vibrance = 0.2
        XCTAssertEqual(s.cleared.baseExposure, 1.3)
        XCTAssertEqual(s.cleared.vibrance, 0)
    }

    func testSameDecode() {
        var a = EditSettings(), b = EditSettings()
        b.shadows = 0.3
        XCTAssertTrue(a.sameDecode(as: b))
        b.exposure = 1
        XCTAssertFalse(a.sameDecode(as: b))
        a.baseExposure = 1
        XCTAssertTrue(a.sameDecode(as: b), "only the total exposure matters")
        b.temperature = 3000
        XCTAssertFalse(a.sameDecode(as: b))
    }

    func testNoiseRoundTrips() throws {
        var s = EditSettings()
        s.noise = .init(luminance: 0.4, color: 0.7, sharpness: 0.6)
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
    }

    /// Version 1 edits had no noise settings: they keep Apple's defaults.
    func testVersionOneHasNoNoise() {
        XCTAssertNil(EditSettings.decode(Data(#"{"version":1,"exposure":0.5}"#.utf8))?.noise)
    }

    /// Early version-4 edits from editor burst stacking (removed) still open, flagged so the
    /// editor can reset what was set for the stack's DNG; the flag is never saved.
    func testOldStackKeyIsFlagged() throws {
        let json = #"{"version":4,"exposure":0.5,"stack":{"keys":["a","b"],"names":["A","B"],"reference":0}}"#
        let s = try XCTUnwrap(EditSettings.decode(Data(json.utf8)))
        XCTAssertEqual(s.exposure, 0.5)
        XCTAssertTrue(s.madeOnStack)
        XCTAssertFalse(try XCTUnwrap(EditSettings.decode(try s.encoded())).madeOnStack)
        XCTAssertFalse(EditSettings().madeOnStack)
    }

    func testNoiseIsADecodeChange() {
        let a = EditSettings()
        var b = a
        b.noise = .init(luminance: 0.3, color: 0.6, sharpness: 0.8)
        XCTAssertFalse(a.sameDecode(as: b))
    }

    func testCropClamps() {
        let c = EditSettings.Crop(x: 0.9, y: -0.2, width: 0.5, height: 0.01).clamped
        XCTAssertEqual(c.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(c.y, 0)
        XCTAssertEqual(c.height, 0.05, accuracy: 1e-9)
    }
}

final class ScopesTests: XCTestCase {
    func pixels(_ rgb: [(UInt8, UInt8, UInt8)]) -> [UInt8] { rgb.flatMap { [$0.0, $0.1, $0.2, 255] } }

    func testGreyIsCentreAndRedIsAtItsTarget() {
        let n = Scopes.vectorSize
        let grey = Scopes(rgba: pixels([(128, 128, 128)]), width: 1, height: 1)
        XCTAssertEqual(grey.vector[(n / 2) * n + n / 2], 1)

        let red = Scopes(rgba: pixels([(191, 0, 0)]), width: 1, height: 1)
        let target = Scopes.targets.first { $0.label == "R" }!.position
        let x = Int(Double(n) / 2 + target.x * Double(n) / 2), y = Int(Double(n) / 2 - target.y * Double(n) / 2)
        let hit = (max(0, y - 1)...min(n - 1, y + 1)).contains { yy in
            (max(0, x - 1)...min(n - 1, x + 1)).contains { red.vector[yy * n + $0] == 1 }
        }
        XCTAssertTrue(hit)
    }

    func testVectorTintIsTheColourAtEachBin() {
        let n = Scopes.vectorSize
        // The centre is white; red's bin is red, at either zoom.
        let centre = Scopes.vectorTint(zoom: 1)[(n / 2) * n + n / 2]
        XCTAssertEqual(centre.r, 1, accuracy: 0.02); XCTAssertEqual(centre.g, 1, accuracy: 0.02); XCTAssertEqual(centre.b, 1, accuracy: 0.02)
        for zoom in [1.0, 2.0] {
            let red = Scopes(rgba: pixels([(120, 20, 20)]), width: 1, height: 1, zoom: zoom)
            let tint = Scopes.vectorTint(zoom: zoom)[red.vector.firstIndex { $0 > 0 }!]
            // Red, about halfway out: a light red.
            XCTAssertEqual(tint.r, 1)
            XCTAssertLessThan(tint.g, 0.6)
            XCTAssertEqual(tint.g, tint.b, accuracy: 0.05)
        }
    }

    func testRedTargetSitsAtTheUsualAngle() {
        let r = Scopes.targets.first { $0.label == "R" }!.position
        XCTAssertEqual(atan2(r.y, r.x) * 180 / .pi, 103, accuracy: 3)
        XCTAssertLessThan(hypot(r.x, r.y), 1)
    }

    func testPixelReadsTheColourUnderAPoint() throws {
        // Two pixels across, two down: red, green over blue, white (row 0 at the top).
        let px = pixels([(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)])
        let provider = try XCTUnwrap(CGDataProvider(data: Data(px) as CFData))
        let image = try XCTUnwrap(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
                                          space: SRGB.space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let topRight = try XCTUnwrap(Scopes.pixel(of: image, at: CGPoint(x: 0.9, y: 0.1)))
        XCTAssertEqual(topRight.g, 1); XCTAssertEqual(topRight.r, 0)
        let bottomLeft = try XCTUnwrap(Scopes.pixel(of: image, at: CGPoint(x: 0.1, y: 0.9)))
        XCTAssertEqual(bottomLeft.b, 1); XCTAssertEqual(bottomLeft.r, 0)
        XCTAssertEqual(Scopes.pixel(of: image, at: CGPoint(x: 1, y: 1))?.r, 1)
        XCTAssertNil(Scopes.pixel(of: image, at: CGPoint(x: -0.1, y: 0.5)))
    }

    func testHistogramCountsEachChannelAndLuma() {
        let h = Scopes(rgba: pixels([(255, 0, 0), (0, 0, 0), (128, 128, 128)]), width: 3, height: 1).histogram
        XCTAssertEqual(h.red[255], 1)
        XCTAssertEqual(h.red[0], 1)
        XCTAssertEqual(h.green[0], 2)
        XCTAssertEqual(h.blue[128], 1)
        // Grey's luma is its level; pure red's is Rec.709's 0.2126.
        XCTAssertEqual(h.luma[128], 1)
        XCTAssertEqual(h.luma[54], 1)
        XCTAssertEqual(h.luma.reduce(0, +), 3)
    }

    func testHistogramScaleIgnoresANarrowSpike() {
        var h = Scopes.Histogram.empty
        // A broad hill 40 levels wide, 100 tall, and a spike 3 levels wide near black.
        for i in 100..<140 { h.luma[i] = 100 }
        for i in 3..<6 { h.luma[i] = 10_000 }
        h.luma[0] = 50_000  // clipped: never counts
        func peak() -> Double { Scopes.Histogram.peak([Scopes.Histogram.smoothed(h.luma, points: 64)]) }
        XCTAssertEqual(peak(), 100, accuracy: 0.5)
        // Up to about 7 levels wide still runs off the top.
        for i in 3..<10 { h.luma[i] = 10_000 }
        XCTAssertEqual(peak(), 100, accuracy: 0.5)
        // A taller hill sets the scale.
        h.luma[3..<10] = ArraySlice(repeating: 0, count: 7)
        for i in 105..<135 { h.luma[i] = 130 }
        XCTAssertEqual(peak(), 130, accuracy: 0.5)
    }

    func testZoomDoublesDistance() {
        let n = Scopes.vectorSize
        let px = pixels([(128, 128, 160)])
        func column(_ s: Scopes) -> Int { s.vector.firstIndex { $0 > 0 }! % n - n / 2 }
        let a = column(Scopes(rgba: px, width: 1, height: 1, zoom: 1))
        let b = column(Scopes(rgba: px, width: 1, height: 1, zoom: 2))
        XCTAssertEqual(Double(b), Double(a) * 2, accuracy: 1.5)
    }

    func testWaveformRowsFollowLuma() {
        // Left column black, right column white.
        let s = Scopes(rgba: pixels([(0, 0, 0), (255, 255, 255)]), width: 2, height: 1)
        let h = Scopes.waveformHeight
        XCTAssertEqual(s.waveformWidth, 2)
        XCTAssertEqual(s.waveform[(h - 1) * 2 + 0], 1)  // bottom row, left
        XCTAssertEqual(s.waveform[0 * 2 + 1], 1)        // top row, right
        XCTAssertNotNil(s.vectorImage())
        XCTAssertNotNil(s.waveformImage())
    }
}

final class EditRendererTests: XCTestCase {
    /// A small linear DNG through our own writer: left half grey, right half a quarter of it.
    func fixture() throws -> EditRenderer.Source {
        let w = 600, h = 400
        let wb: [Float] = [1.9, 1.0, 1.6]
        let xt1: [Float] = [8458, -2451, -855, -4597, 12447, 2407, -1475, 2482, 6526].map { $0 / 10000 }
        var px = [Float16](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                for c in 0..<3 { px[(y * w + x) * 3 + c] = Float16(0.18 / wb[c] * (x < w / 2 ? 1 : 0.25)) }
            }
        }
        let exif: [String: Any] = [kCGImagePropertyExifISOSpeedRatings as String: [400]]
        let image = LinearImage(width: w, height: h, samples: .half(px), crop: (0, 0, w, h), wb: wb, camXYZ: xt1,
                                make: "FUJIFILM", model: "X-T1", properties: [kCGImagePropertyExifDictionary as String: exif])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dng")
        try DNGWriter.write(image, to: url, baselineExposure: 0, preview: nil)
        return try EditRenderer.Source(url: url)
    }

    /// Mean linear RGB of the left half.
    func leftMean(_ image: CIImage) -> SIMD3<Float> {
        let e = image.extent.integral
        let w = Int(e.width), h = Int(e.height)
        var b = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &b, rowBytes: w * 16, bounds: e, format: .RGBAf,
                                    colorSpace: EditRenderer.linearSRGB)
        var s = SIMD3<Float>(repeating: 0)
        var n: Float = 0
        for y in 0..<h { for x in 0..<(w / 2) {
            let i = (y * w + x) * 4
            s += SIMD3(b[i], b[i + 1], b[i + 2])
            n += 1
        } }
        return s / n
    }

    func testExposureBrightensAndApproximationIsClose() throws {
        let src = try fixture()
        var plus = EditSettings()
        plus.exposure = 1
        let base = try EditRenderer.decode(src, settings: EditSettings())
        let real = leftMean(try EditRenderer.decode(src, settings: plus))
        let approx = leftMean(EditRenderer.approximate(base, decodedWith: EditSettings(), as: plus, source: src))
        XCTAssertGreaterThan(real.y, leftMean(base).y * 1.4)
        XCTAssertEqual(approx.y, real.y, accuracy: real.y * 0.35)
    }

    func testWhiteBalanceApproximationGoesTheSameWay() throws {
        let src = try fixture()
        var warm = EditSettings()
        warm.temperature = src.asShotTemperature + 1500
        let base = try EditRenderer.decode(src, settings: EditSettings())
        let real = leftMean(try EditRenderer.decode(src, settings: warm))
        let approx = leftMean(EditRenderer.approximate(base, decodedWith: EditSettings(), as: warm, source: src))
        let b0 = leftMean(base)
        // Red-to-blue ratio moves the same direction in both.
        let realShift = real.x / real.z - b0.x / b0.z, approxShift = approx.x / approx.z - b0.x / b0.z
        XCTAssertGreaterThan(realShift * approxShift, 0, "real \(realShift), approx \(approxShift)")
    }

    func testCropAndStraighten() throws {
        let src = try fixture()
        var s = EditSettings()
        s.crop = .init(x: 0.25, y: 0, width: 0.5, height: 0.5)
        s.straighten = 3
        let out = try EditRenderer.render(src, settings: s)
        XCTAssertEqual(out.extent.origin, .zero)
        XCTAssertEqual(out.extent.width, src.size.width / 2, accuracy: 1)
        XCTAssertEqual(out.extent.height, src.size.height / 2, accuracy: 1)
    }

    /// Every rotation and mirror: geometry() moves each pixel to `orientedPoint`, the finished
    /// size is `orientedSize`, and `shownCrop` and `decodedPoint` turn back.
    func testRotationAndMirror() throws {
        // Each pixel's red is its column, green its row (top-left origin), in a 6 × 4 picture.
        let (w, h) = (6, 4)
        // Bitmap rows run top-down, as `render(toBitmap:)` writes them.
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            (bytes[i], bytes[i + 1], bytes[i + 2]) = (UInt8(x * 40), UInt8(y * 60), 0)
        } }
        let image = CIImage(bitmapData: Data(bytes), bytesPerRow: w * 4, size: CGSize(width: w, height: h),
                            format: .RGBA8, colorSpace: nil)
        for rotation in 0..<4 { for mirrored in [false, true] {
            var s = EditSettings()
            (s.rotation, s.mirrored) = (rotation, mirrored)
            let out = EditRenderer.geometry(image, settings: s)
            let size = s.orientedSize(CGSize(width: w, height: h))
            XCTAssertEqual(out.extent, CGRect(origin: .zero, size: size), "\(rotation) \(mirrored)")
            let (ow, oh) = (Int(size.width), Int(size.height))
            var px = [UInt8](repeating: 0, count: ow * oh * 4)
            CIContext(options: [.workingColorSpace: NSNull()])
                .render(out, toBitmap: &px, rowBytes: ow * 4, bounds: out.extent, format: .RGBA8, colorSpace: nil)
            for (x, y) in [(0, 0), (5, 0), (2, 3), (4, 1)] {
                let p = CGPoint(x: (Double(x) + 0.5) / Double(w), y: (Double(y) + 0.5) / Double(h))
                let q = s.orientedPoint(p)
                let (qx, qy) = (Int(q.x * Double(ow)), Int(q.y * Double(oh)))
                let i = (qy * ow + qx) * 4
                XCTAssertEqual(px[i], UInt8(x * 40), "red at \(x),\(y) rotation \(rotation) mirrored \(mirrored)")
                XCTAssertEqual(px[i + 1], UInt8(y * 60), "green at \(x),\(y) rotation \(rotation) mirrored \(mirrored)")
                let back = s.unorientedPoint(q)
                XCTAssertEqual(back.x, p.x, accuracy: 1e-9)
                XCTAssertEqual(back.y, p.y, accuracy: 1e-9)
            }
            var crop = s
            crop.crop = .init(x: 0.1, y: 0.2, width: 0.3, height: 0.5)
            let shown = crop.shownCrop
            crop.shownCrop = shown
            XCTAssertEqual(crop.crop.x, 0.1, accuracy: 1e-9)
            XCTAssertEqual(crop.crop.y, 0.2, accuracy: 1e-9)
            XCTAssertEqual(crop.crop.width, 0.3, accuracy: 1e-9)
            XCTAssertEqual(crop.crop.height, 0.5, accuracy: 1e-9)
            XCTAssertEqual(shown.width, crop.turnsSideways ? 0.5 : 0.3, accuracy: 1e-9)
        } }
    }

    /// Rotate left four times, or mirror twice, is where it started; a mirror on its side flips
    /// the picture left to right as shown.
    func testRotateLeftAndMirrorShown() {
        var s = EditSettings()
        s.rotateLeft()
        XCTAssertEqual(s.rotation, 3)
        let p = CGPoint(x: 0.2, y: 0.7)
        let before = s.orientedPoint(p)
        s.mirrorShown()
        let after = s.orientedPoint(p)
        XCTAssertEqual(after.x, 1 - before.x, accuracy: 1e-9)
        XCTAssertEqual(after.y, before.y, accuracy: 1e-9)
        s.mirrorShown()
        for _ in 0..<4 { s.rotateLeft() }
        XCTAssertEqual(s.rotation, 3)
        XCTAssertFalse(s.mirrored)
    }

    /// Every value an editor tool sets is in one `Part`: a busy edit with every part copied
    /// from a fresh one is that fresh one. A new field left out of the parts fails here.
    func testPartsCoverEveryToolValue() throws {
        var s = EditSettings()
        s.baseExposure = 0.3
        // Every coded value except the version, base exposure, the lens's focal length, Local
        // shares and the Clarity and blend flags (not a tool's), set away from its default
        // through the JSON keys; lists (removals) set after.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])
        let region: [String: Any] = ["exposure": 0.5, "highlights": -0.3, "shadows": 0.2, "contrast": 0.2, "dehaze": 0.1, "saturation": 0.1,
                                     "temperature": 0.1, "tint": 0.1, "texture": 0.1, "clarity": 0.1, "sharpening": 0.1]
        let skip: Set = ["version", "baseExposure", "focal35", "shadowsLocal", "highlightsLocal", "unsharpClarity", "linearMaskBlend", "drawnLightBlend"]
        for (key, value) in json where !skip.contains(key) {
            switch value {
            case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): json[key] = !n.boolValue
            case let n as NSNumber where key == "rotation": json[key] = n.intValue + 1
            case let n as NSNumber: json[key] = n.doubleValue + 0.25
            case is [String: Any] where key == "crop": json[key] = ["x": 0.1, "y": 0.1, "width": 0.5, "height": 0.5]
            case is [String: Any] where key == "noise": json[key] = ["luminance": 0.9, "color": 0.9, "sharpness": 0.9]
            case is [String: Any]: json[key] = region
            default: break
            }
        }
        for key in ["temperature", "tint"] { json[key] = 5000 }
        json["stock"] = "portra400"
        json["noise"] = ["luminance": 0.9, "color": 0.9, "sharpness": 0.9]
        var busy = try XCTUnwrap(EditSettings.decode(JSONSerialization.data(withJSONObject: json)))
        let area = MaskFile(hash: "a", x: 0, y: 0, width: 8, height: 8, left: 0, top: 0, boxWidth: 1, boxHeight: 1)
        busy.removals = [Removal(kind: .object, area: area)]
        let start = s.cleared
        XCTAssertTrue(EditSettings.Part.allCases.allSatisfy { busy.differs(in: $0, from: start) })
        for part in EditSettings.Part.allCases { busy.copy(part, from: start) }
        XCTAssertEqual(busy, start)
    }

    /// Version 16: a mask's Highlights, and Windows' and Sky's tone blended in stops; edits from
    /// 15 and earlier keep blending in light. (Since 17 any edit with masks saves as 17.)
    func testMaskHighlightsVersion() throws {
        var skin = EditSettings()
        skin[.skin].highlights = -0.5
        XCTAssertEqual(skin[.skin].highlights, -0.5)
        // A mask's Highlights read the analysis's base layer, whatever else the edit uses.
        XCTAssertTrue(EditAnalysis.isNeeded(for: skin))
        let back = try XCTUnwrap(EditSettings.decode(skin.encoded()))
        XCTAssertEqual(back[.skin].highlights, -0.5)
        XCTAssertFalse(back.linearMaskBlend)
        // An edit from 15 blends Windows and Sky in light; Highlights (new) are in stops anyway.
        var old = try XCTUnwrap(EditSettings.decode(Data(#"{"version":15,"windows":{"exposure":-1}}"#.utf8)))
        XCTAssertTrue(old.linearMaskBlend)
        let windows = try XCTUnwrap(old.layerIndex(.windows))
        XCTAssertFalse(old.blendsInStops(old.layers[windows]))
        XCTAssertFalse(old.usesVersion16Masks)
        old[.windows].highlights = -0.3
        XCTAssertTrue(old.blendsInStops(old.layers[windows]))
        XCTAssertTrue(old.usesVersion16Masks)
        XCTAssertEqual(old.forStorage.version, EditSettings.layersVersion)
    }

    /// A flat grey `y` (linear) through `region`'s masked tone with `adjustments`, under a mask of
    /// `mask`: the light out.
    static func masked(_ y: Double, _ adjustments: EditSettings.MaskAdjustments, region: MaskRegion, mask: Double = 1,
                       stock: FilmStock) -> Double {
        let light = CIImage(color: CIColor(red: y, green: y, blue: y, colorSpace: EditRenderer.linearSRGB)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        // A mask's values are as they are (`EditRenderer.lumaImage`), not colour-managed.
        let m = CIImage(color: CIColor(red: mask, green: mask, blue: mask, colorSpace: EditRenderer.linearSRGB)!).cropped(to: light.extent)
        let out = FilmLight.maskedTone(light, mask: m, adjustments: adjustments, region: region,
                                       pivot: 0.18, base: EditRenderer.grey(light), shift: 0, stock: stock, exposure: 0)
        var px = [Float](repeating: 0, count: 4)
        EditRenderer.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        return Double(px[1])
    }

    /// A region's Highlights pull only its bright end: a grey well under the knee is untouched,
    /// one well over comes down, and blending in stops darkens a half-masked pixel by half the
    /// stops.
    func testRegionHighlightsAndStopsBlend() throws {
        let stock = try XCTUnwrap(StockLibrary.standard)
        let knee = FilmLight.light(rendering: FilmTuning.skinHighlights.knee, stock: stock, exposure: 0)
        func gained(_ y: Double, amount: Double, mask: Double = 1, exposure: Double = 0) -> Double {
            Self.masked(y, .init(exposure: exposure, highlights: amount), region: .skin, mask: mask, stock: stock)
        }
        XCTAssertEqual(gained(knee / 2, amount: -1), knee / 2, accuracy: knee * 0.01)
        let bright = knee * 4
        XCTAssertLessThan(gained(bright, amount: -1), bright * 0.5)
        XCTAssertGreaterThan(gained(bright, amount: -1), knee, "a shoulder, not a cut")
        XCTAssertEqual(gained(0.5, amount: 0, mask: 0.5, exposure: -4), 0.5 * pow(2, -2), accuracy: 0.01)
    }

    /// Version 19: the Background mask's Highlights (a sunlit background behind people in shade):
    /// kept through its sliders, saved as 19 only when used, and a shoulder of its own.
    func testBackgroundHighlights() throws {
        XCTAssertTrue(MaskRegion.background.sliders.contains(.highlights))
        var s = EditSettings()
        s[.background] = .init(exposure: -0.13)
        XCTAssertEqual(s.forStorage.version, EditSettings.layersVersion, "without Highlights, as before")
        s[.background].highlights = -0.6
        XCTAssertEqual(s[.background].highlights, -0.6)
        XCTAssertTrue(EditAnalysis.isNeeded(for: s), "Highlights read the base layer")
        XCTAssertEqual(s.forStorage.version, 19)
        let back = try XCTUnwrap(EditSettings.decode(s.encoded()))
        XCTAssertEqual(back[.background].highlights, -0.6)

        let stock = try XCTUnwrap(StockLibrary.standard)
        let knee = FilmLight.light(rendering: FilmTuning.backgroundHighlights.knee, stock: stock, exposure: 0)
        func pulled(_ y: Double) -> Double { Self.masked(y, .init(highlights: -1), region: .background, stock: stock) }
        XCTAssertEqual(pulled(knee / 2), knee / 2, accuracy: knee * 0.01, "mid-tones kept")
        XCTAssertLessThan(pulled(knee * 4), knee * 4 * 0.6, "the bright end down")
    }

    /// Version 24: Highlights on drawn masks (gradients, the brush, smart selections): shown,
    /// saved as 24 only when used, read back, and pulling only the bright end.
    func testDrawnMaskHighlights() throws {
        for region in [MaskRegion.linearGradient, .radialGradient, .brush, .selected] {
            XCTAssertTrue(region.sliders.contains(.highlights), "\(region)")
        }
        // As an edit from before 35 (its tone in light), so it saves at the versions tested.
        var s = EditSettings()
        s.drawnLightBlend = true
        let id = s.addMaskItem(.brush)
        s[layer: id].exposure = 0.3
        XCTAssertEqual(s.forStorage.version, EditSettings.maskSelectionsVersion, "without Highlights, as before")
        s[layer: id].highlights = -0.5
        XCTAssertTrue(EditAnalysis.isNeeded(for: s), "Highlights read the base layer")
        XCTAssertEqual(s.forStorage.version, 24)
        let back = try XCTUnwrap(EditSettings.decode(s.encoded()))
        XCTAssertEqual(back[layer: id].highlights, -0.5)

        let stock = try XCTUnwrap(StockLibrary.standard)
        let knee = FilmLight.light(rendering: FilmTuning.drawnHighlights.knee, stock: stock, exposure: 0)
        func pulled(_ y: Double) -> Double { Self.masked(y, .init(highlights: -1), region: .brush, stock: stock) }
        XCTAssertEqual(pulled(knee / 2), knee / 2, accuracy: knee * 0.01, "mid-tones kept")
        XCTAssertLessThan(pulled(knee * 4), knee * 4 * 0.6, "the bright end down")
    }

    /// Version 25: a mask's own wheels: on every region but the Person, kept only when used, saved
    /// as 25 only then, read back, and enough to make a layer active. Its old mixer is dropped.
    func testMaskColorTools() throws {
        XCTAssertFalse(MaskRegion.person.hasColorTools, "People's colour is its Skin's")
        XCTAssertTrue(MaskRegion.skin.hasColorTools)
        XCTAssertTrue(MaskRegion.brush.hasColorTools)

        // As an edit from before 35 (its tone in light), so it saves at the versions tested.
        var s = EditSettings()
        s.drawnLightBlend = true
        let id = s.addMaskItem(.brush)
        s[layer: id].exposure = 0.3
        XCTAssertEqual(s.forStorage.version, EditSettings.maskSelectionsVersion, "without them, as before")

        var a = EditSettings.MaskAdjustments()
        a.colorGrading.balance = 0.4
        XCTAssertTrue(a.isIdentity, "Balance alone changes nothing")
        a.colorGrading.midtones = .init(hue: 30, saturation: 0.2)
        XCTAssertFalse(a.isIdentity)
        a.colorGrading = ColorGrading()
        XCTAssertNil(a.grading, "untouched wheels aren't kept")

        s[layer: id].colorGrading.shadows = .init(hue: 200, saturation: 0.3)
        XCTAssertEqual(s.forStorage.version, 25)
        let back = try XCTUnwrap(EditSettings.decode(s.encoded()))
        XCTAssertEqual(back[layer: id].colorGrading.shadows.saturation, 0.3)

        // An older edit's mask mixer opens without it.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])
        var layers = try XCTUnwrap(json["layers"] as? [[String: Any]])
        var adjustments = try XCTUnwrap(layers[0]["adjustments"] as? [String: Any])
        adjustments["mixer"] = ["channels": ["red": ["hue": 0.3]]]
        layers[0]["adjustments"] = adjustments
        json["layers"] = layers
        let mixed = try XCTUnwrap(EditSettings.decode(JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(mixed, back, "the mixer dropped")
        XCTAssertFalse(String(decoding: try mixed.encoded(), as: UTF8.self).contains("mixer"))

        // Only the mask's: the whole frame's are untouched.
        XCTAssertTrue(back.colorGrading.isIdentity)

        // A layer with only its wheels set is active (rendered, its masks measured).
        var only = EditSettings()
        let lone = only.addMaskItem(.brush)
        only[layer: lone].colorGrading.highlights = .init(hue: 60, saturation: 0.2)
        XCTAssertEqual(only.forStorage.version, 25)
        XCTAssertTrue(try XCTUnwrap(only.layers.first { $0.id == lone }).isActive)
    }

    func testFinishedSizeIsGeometrys() {
        let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 400))
        var s = EditSettings()
        s.crop = .init(x: 0.1, y: 0.2, width: 0.5, height: 0.25)
        for rotation in 0..<4 {
            s.rotation = rotation
            let size = s.finishedSize(of: image.extent.size)
            let out = EditRenderer.geometry(image, settings: s).extent.size
            XCTAssertEqual(size.width, out.width, accuracy: 1)
            XCTAssertEqual(size.height, out.height, accuracy: 1)
        }
        s.rotation = -1
        XCTAssertEqual(s.rotation, 3)
    }

    func testRotationRoundTripsAndBeforeKeepsIt() throws {
        var s = EditSettings()
        (s.rotation, s.mirrored) = (1, true)
        let decoded = try XCTUnwrap(EditSettings.decode(try s.encoded()))
        XCTAssertEqual(decoded.rotation, 1)
        XCTAssertTrue(decoded.mirrored)
        XCTAssertEqual(s.before.rotation, 1)
        XCTAssertTrue(s.before.mirrored)
        XCTAssertEqual(EditSettings.decode(Data(#"{"version":13}"#.utf8))?.rotation, 0)
    }

    /// Only an edit that's rotated or mirrored needs a version-14 app to open it.
    func testUnturnedEditsSaveAsVersion13() throws {
        func version(_ s: EditSettings) throws -> Int? {
            try (JSONSerialization.jsonObject(with: s.encoded()) as? [String: Any])?["version"] as? Int
        }
        var s = EditSettings()
        s.straighten = 2
        XCTAssertEqual(try version(s), 13)
        s.mirrored = true
        XCTAssertEqual(try version(s), 14)
        (s.mirrored, s.rotation) = (false, 2)
        XCTAssertEqual(try version(s), 14)
    }

    /// Flipped, the same Straighten drag still turns the picture the same way on screen.
    func testShownStraightenFollowsTheMirror() {
        var s = EditSettings()
        s.shownStraighten = 3
        XCTAssertEqual(s.straighten, 3)
        s.mirrorShown()
        XCTAssertEqual(s.shownStraighten, -3)
        s.shownStraighten = 3
        XCTAssertEqual(s.straighten, -3)
    }

    func testDecodedPointUndoesStraightenAndCrop() {
        var s = EditSettings()
        s.straighten = 7
        s.crop = .init(x: 0.2, y: 0.1, width: 0.5, height: 0.6)
        let size = CGSize(width: 600, height: 400)
        // Forward, the way geometry() moves pixels: straighten, then crop.
        let decoded = CGPoint(x: 0.4, y: 0.55)
        let moved = CGPoint(x: decoded.x * 600, y: (1 - decoded.y) * 400)
            .applying(Upright.turn(extent: CGRect(origin: .zero, size: size), degrees: 7))
        let straight = CGPoint(x: moved.x / 600, y: 1 - moved.y / 400)
        let shown = CGPoint(x: (straight.x - 0.2) / 0.5, y: (straight.y - 0.1) / 0.6)
        let back = EditRenderer.decodedPoint(shown, settings: s, size: size, cropShown: true)
        XCTAssertEqual(back.x, decoded.x, accuracy: 1e-9)
        XCTAssertEqual(back.y, decoded.y, accuracy: 1e-9)
        // The straightened picture still covers the whole frame.
        let t = Upright.turn(extent: CGRect(origin: .zero, size: size), degrees: 7)
        XCTAssertTrue(CGRect(origin: .zero, size: size).applying(t).contains(CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)))
    }

    func testHEICIsTenBitP3WithMetadata() throws {
        let src = try fixture()
        var s = EditSettings()
        s.shadows = 0.4
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).heic")
        try EditRenderer.writeHEIC(src, settings: s, to: out)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyDepth] as? Int, 10)
        XCTAssertEqual(props[kCGImagePropertyProfileName] as? String, "Display P3")
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual((exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first, 400)
    }
}

final class EditorStage23Tests: XCTestCase {
    /// Left third dark, middle mid-grey, right third bright, as a small linear DNG.
    func fixture() throws -> EditRenderer.Source { try Self.bandsDNG() }

    /// 600×300 linear DNG (X-T1 colour): thirds at 0.01, 0.1 and 0.6 of white, times `tint` per
    /// channel, with a fine checker (0 or +10 %, so each band averages 5 % over its level) so
    /// contrast and scaling have detail to work on.
    static func bandsDNG(tint: SIMD3<Float> = SIMD3(repeating: 1)) throws -> EditRenderer.Source {
        let w = 600, h = 300
        let wb: [Float] = [1.9, 1.0, 1.6]
        let xt1: [Float] = [8458, -2451, -855, -4597, 12447, 2407, -1475, 2482, 6526].map { $0 / 10000 }
        var px = [Float16](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w {
            let level: Float = x < w / 3 ? 0.01 : x < 2 * w / 3 ? 0.1 : 0.6
            let t: Float = 1 + 0.1 * Float((x / 4 + y / 4) % 2)
            for c in 0..<3 { px[(y * w + x) * 3 + c] = Float16(level * t * tint[c] / wb[c]) }
        } }
        let image = LinearImage(width: w, height: h, samples: .half(px), crop: (0, 0, w, h), wb: wb, camXYZ: xt1,
                                make: "FUJIFILM", model: "X-T1", properties: [:])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).dng")
        try DNGWriter.write(image, to: url, baselineExposure: 0, preview: nil)
        return try EditRenderer.Source(url: url)
    }

    /// Mean linear luminance of each third.
    func thirds(_ image: CIImage) -> [Float] {
        let e = image.extent.integral
        let w = Int(e.width), h = Int(e.height)
        var b = [Float](repeating: 0, count: w * h * 4)
        EditRenderer.context.render(image, toBitmap: &b, rowBytes: w * 16, bounds: e, format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        var sums = [Float](repeating: 0, count: 3), counts = [Float](repeating: 0, count: 3)
        for y in 0..<h { for x in 0..<w {
            // Skip the borders between thirds.
            let third = x * 3 / w
            let inner = abs(Float(x) - Float(w) * (Float(third) + 0.5) / 3) < Float(w) / 10
            guard inner else { continue }
            let i = (y * w + x) * 4
            sums[third] += 0.2126 * b[i] + 0.7152 * b[i + 1] + 0.0722 * b[i + 2]
            counts[third] += 1
        } }
        return zip(sums, counts).map { $0 / $1 }
    }

    func testAnalysisAirlight() throws {
        let a = try EditAnalysis.analyze(try fixture(), settings: EditSettings())
        XCTAssertGreaterThan(a.airlight.y, 0.3, "the bright third is the haze colour")
    }

    /// A dark head against a lighter, hazy wall: the haze map stays the wall's just outside the
    /// head, instead of the head's darkness spreading a patch outward (a halo after dehaze).
    func testHazeMapDoesNotSpreadDarkObjects() {
        let size = 1500.0, centre = CIVector(x: 750, y: 500), radius = 150.0
        let wall = CIImage(color: CIColor(red: 0.45, green: 0.42, blue: 0.40)).cropped(to: CGRect(x: 0, y: 0, width: size, height: 1000))
        let head = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": centre, "inputRadius0": radius, "inputRadius1": radius + 1,
            "inputColor0": CIColor(red: 0.03, green: 0.03, blue: 0.03), "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
        ])!.outputImage!.cropped(to: wall.extent).composited(over: wall)
        let a = EditAnalysis.analyze(decoded: head, settings: EditSettings())
        let map = a.darkChannel, k = map.extent.width / size
        let px = EditRenderer.rgbaFloats(map, bounds: map.extent, colorSpace: nil)
        let w = Int(map.extent.width)
        func value(atX x: Double) -> Float { px[(Int(500 * k) * w + Int(x * k)) * 4] }
        let farWall = value(atX: 100), nearWall = value(atX: 750 + radius + 8), inside = value(atX: 750)
        XCTAssertLessThan(inside, farWall * 0.3, "the head reads as haze-free")
        XCTAssertEqual(nearWall, farWall, accuracy: farWall * 0.05, "the wall right outside it is still hazy")
    }

    func testDehazeDeepensContrastAndPreviewMatchesFull() throws {
        let src = try fixture()
        var s = EditSettings()
        s.dehaze = 1
        s.shadows = 0.5
        let plain = thirds(try EditRenderer.render(src, settings: EditSettings()))
        let full = thirds(try EditRenderer.render(src, settings: s))
        XCTAssertGreaterThan(full[2] / full[1], plain[2] / plain[1] * 0.98)
        let half = thirds(try EditRenderer.render(src, settings: s, scale: 0.5))
        for k in 0..<3 { XCTAssertEqual(half[k], full[k], accuracy: full[k] * 0.06, "third \(k)") }
    }
}

final class PeopleTests: XCTestCase {
    func testSkinLikelihood() {
        XCTAssertGreaterThan(PeopleMask.skinLikelihood(0.8, 0.6, 0.5), 0.8, "light skin")
        XCTAssertGreaterThan(PeopleMask.skinLikelihood(0.55, 0.38, 0.28), 0.5, "darker skin")
        XCTAssertLessThan(PeopleMask.skinLikelihood(0.2, 0.3, 0.8), 0.01, "blue shirt")
        XCTAssertLessThan(PeopleMask.skinLikelihood(0.5, 0.5, 0.5), 0.01, "grey")
        XCTAssertLessThan(PeopleMask.skinLikelihood(0.2, 0.7, 0.2), 0.01, "green")
        XCTAssertLessThan(PeopleMask.skinLikelihood(0.05, 0.03, 0.02), 0.01, "near black")
    }

    /// Face Enhance's amounts round-trip; early version-6 edits had one amount for all of them,
    /// and edits before version 10 one for teeth and lips.
    func testFaceEnhanceSettings() throws {
        var enhanced = EditSettings(); enhanced.faceSkin = 0.6; enhanced.faceTeeth = 0.3; enhanced.faceLips = 0.1
        let round = try XCTUnwrap(EditSettings.decode(try enhanced.encoded()))
        XCTAssertEqual([round.faceSkin, round.faceEyes, round.faceTeeth, round.faceLips], [0.6, 0, 0.3, 0.1])
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: enhanced.encoded()) as? [String: Any])
        XCTAssertNil(saved["faceMouth"])
        let mouth = try XCTUnwrap(EditSettings.decode(Data(#"{"version":9,"faceEyes":0.2,"faceMouth":0.4}"#.utf8)))
        XCTAssertEqual([mouth.faceSkin, mouth.faceEyes, mouth.faceTeeth, mouth.faceLips], [0, 0.2, 0.4, 0.4], "teeth and lips were one")
        let early = try XCTUnwrap(EditSettings.decode(Data(#"{"version":6,"faceEnhance":0.5}"#.utf8)))
        XCTAssertEqual([early.faceSkin, early.faceEyes, early.faceTeeth, early.faceLips], [0.5, 0.5, 0.5, 0.5], "early single amount")
        let both = try XCTUnwrap(EditSettings.decode(Data(#"{"version":6,"faceEnhance":0.5,"faceSkin":0.2}"#.utf8)))
        XCTAssertEqual([both.faceSkin, both.faceEyes, both.faceTeeth, both.faceLips], [0.2, 0, 0, 0], "the parts win over the early amount")
    }

    func testPeopleSettingsRoundTripAndNoPeopleIsHarmless() throws {
        var s = EditSettings()
        s[.person].exposure = 0.5
        s[.skin].saturation = -0.3
        XCTAssertEqual(EditSettings.decode(try s.encoded()), s)
        XCTAssertTrue(s.usesPeople)
        // A grey DNG has no people: the People sliders change nothing.
        let src = try EditRendererTests().fixture()
        let plain = EditRendererTests().leftMean(try EditRenderer.render(src, settings: EditSettings()))
        let edited = EditRendererTests().leftMean(try EditRenderer.render(src, settings: s))
        XCTAssertEqual(edited.y, plain.y, accuracy: plain.y * 0.01)
    }
}

/// Skin smoothing without photos: deep shadows survive the log round trip, and a red blotch on
/// even skin is evened out while its light and fine texture stay.
final class SkinSmoothingTests: XCTestCase {
    private func solid(_ e: CGRect, _ r: Double, _ g: Double, _ b: Double) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: EditRenderer.linearSRGB)!).cropped(to: e)
    }

    func testDeepShadowsSurviveAtNoCut() {
        let e = CGRect(x: 0, y: 0, width: 64, height: 64)
        let skin = solid(e, 1, 1, 1)
        for v in [0.0004, 0.0008, 0.0015, 0.004, 0.02, 0.2] {
            let image = solid(e, v, v * 0.8, v * 0.7)
            let out = EditRenderer.smoothSkin(image, faceWidth: 200, amount: 1, skin: skin)
            let px = EditRenderer.rgbaFloats(out, bounds: CGRect(x: 32, y: 32, width: 1, height: 1), colorSpace: EditRenderer.linearSRGB)
            XCTAssertEqual(Double(px[0]) / v, 1, accuracy: 0.03, "linear \(v)")
            XCTAssertEqual(Double(px[2]) / (v * 0.7), 1, accuracy: 0.03, "linear \(v), blue")
        }
    }

    func testRedBlotchEvenedLightAndTextureKept() {
        let e = CGRect(x: 0, y: 0, width: 200, height: 200)
        // Even skin with a fine checker (pore-like texture) and a redder blotch in the middle.
        var px = [Float](repeating: 0, count: 200 * 200 * 4)
        for y in 0..<200 { for x in 0..<200 {
            let i = (y * 200 + x) * 4, texture: Float = (x + y) % 2 == 0 ? 1.03 : 0.97
            let blotch: Float = hypot(Float(x - 100), Float(y - 100)) < 18 ? 1 : 0
            px[i] = 0.30 * texture * (1 + 0.3 * blotch); px[i + 1] = 0.20 * texture; px[i + 2] = 0.16 * texture; px[i + 3] = 1
        } }
        let image = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: 200 * 16, size: e.size,
                            format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let out = EditRenderer.smoothSkin(image, faceWidth: 600, amount: 1, skin: solid(e, 1, 1, 1))
        let a = EditRenderer.rgbaFloats(image, bounds: e, colorSpace: EditRenderer.linearSRGB)
        let b = EditRenderer.rgbaFloats(out, bounds: e, colorSpace: EditRenderer.linearSRGB)
        func redShare(_ p: [Float], _ x: Int, _ y: Int) -> Float { let i = (y * 200 + x) * 4; return p[i] / (p[i] + p[i + 1] + p[i + 2]) }
        let before = redShare(a, 100, 100) - redShare(a, 160, 160), after = redShare(b, 100, 100) - redShare(b, 160, 160)
        XCTAssertLessThan(after, before * 0.6, "blotch's redness reduced")
        // Light: the channels' mean in stops, as the log curve has it, doesn't move.
        func light(_ p: [Float], _ x: Int, _ y: Int) -> Float {
            let i = (y * 200 + x) * 4, toe = Float(pow(2.0, -8.0))
            return (log2(p[i] + toe) + log2(p[i + 1] + toe) + log2(p[i + 2] + toe)) / 3
        }
        XCTAssertEqual(light(b, 100, 100), light(a, 100, 100), accuracy: 0.01, "the blotch's light kept")
        XCTAssertEqual(light(b, 160, 160), light(a, 160, 160), accuracy: 0.01, "the skin's light kept")
        func texture(_ p: [Float]) -> Float { abs(p[(160 * 200 + 160) * 4 + 1] - p[(160 * 200 + 161) * 4 + 1]) }
        XCTAssertGreaterThan(texture(b), texture(a) * 0.9, "fine texture kept")
    }

    /// Skin's Uniformity: a redder patch wider than Smooth Skin reaches (a red hand, a ruddy
    /// cheek) brought near the skin round it, its light and its fine texture kept.
    func testUniformityEvensWidePatch() {
        let n = 400, e = CGRect(x: 0, y: 0, width: n, height: n)
        var px = [Float](repeating: 0, count: n * n * 4)
        for y in 0..<n { for x in 0..<n {
            let i = (y * n + x) * 4, texture: Float = (x + y) % 2 == 0 ? 1.03 : 0.97
            let patch: Float = hypot(Float(x - 200), Float(y - 200)) < 25 ? 1 : 0
            px[i] = 0.30 * texture * (1 + 0.25 * patch); px[i + 1] = 0.20 * texture; px[i + 2] = 0.16 * texture; px[i + 3] = 1
        } }
        let image = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: n * 16, size: e.size,
                            format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let out = EditRenderer.evenSkin(image, amount: 1, skin: solid(e, 1, 1, 1))
        let a = EditRenderer.rgbaFloats(image, bounds: e, colorSpace: EditRenderer.linearSRGB)
        let b = EditRenderer.rgbaFloats(out, bounds: e, colorSpace: EditRenderer.linearSRGB)
        func at(_ p: [Float], _ x: Int, _ y: Int) -> SIMD3<Float> { let i = (y * n + x) * 4; return SIMD3(p[i], p[i + 1], p[i + 2]) }
        func redShare(_ p: [Float], _ x: Int, _ y: Int) -> Float { let c = at(p, x, y); return c.x / (c.x + c.y + c.z) }
        let before = redShare(a, 200, 200) - redShare(a, 340, 340), after = redShare(b, 200, 200) - redShare(b, 340, 340)
        XCTAssertLessThan(after, before * 0.4, "the patch's redness mostly gone")
        XCTAssertGreaterThan(after, 0, "toward the skin round it, not past it")
        func stops(_ c: SIMD3<Float>) -> Float { (log2(c.x) + log2(c.y) + log2(c.z)) / 3 }
        XCTAssertEqual(stops(at(b, 200, 200)), stops(at(a, 200, 200)), accuracy: 0.02, "its light kept")
        func texture(_ p: [Float]) -> Float { abs(p[(340 * n + 340) * 4 + 1] - p[(340 * n + 341) * 4 + 1]) }
        XCTAssertGreaterThan(texture(b), texture(a) * 0.9, "fine texture kept")
        let none = EditRenderer.rgbaFloats(EditRenderer.evenSkin(image, amount: 0, skin: solid(e, 1, 1, 1)), bounds: e,
                                           colorSpace: EditRenderer.linearSRGB)
        XCTAssertEqual(redShare(none, 200, 200), redShare(a, 200, 200), accuracy: 1e-4, "none at 0")
    }

    /// Version 26: Skin's Uniformity, on Skin only, saved as 26 only when used, and read back.
    func testUniformityStored() throws {
        XCTAssertEqual(MaskRegion.skin.sliders, [.highlights, .uniformity, .temperature, .tint, .saturation])
        XCTAssertFalse(MaskRegion.allCases.contains { $0 != .skin && $0.sliders.contains(.uniformity) })
        XCTAssertFalse(MaskRegion.brush.sliders.contains(.uniformity))
        var s = EditSettings()
        let id = s.addMaskItem(.skin)
        s[layer: id].saturation = 0.2
        XCTAssertLessThan(s.forStorage.version, 26, "without it, as before")
        s[layer: id].uniformity = 0.6
        XCTAssertEqual(s.forStorage.version, 26)
        let back = try XCTUnwrap(EditSettings.decode(s.encoded()))
        XCTAssertEqual(back[layer: id].uniformity, 0.6)
        var only = EditSettings.MaskAdjustments()
        only.uniformity = 0.5
        XCTAssertFalse(only.isIdentity)
    }
}
