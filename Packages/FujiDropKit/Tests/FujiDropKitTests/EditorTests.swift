import CoreImage
@testable import FujiDropKit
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

final class ToneCurveTests: XCTestCase {
    /// The measured peak meets white, whatever Highlights and Whites do to it on the way.
    func testShoulderPeakLandsOnWhiteWithHighlightsAndWhites() {
        let peak = 4.0
        for (h, w) in [(-0.5, 0.0), (0.0, 1.0), (0.5, -1.0), (0.0, 0.0)] {
            let c = ToneCurve(highlights: h, shadows: 0, whites: w, blacks: 0, exposure: 1.5, peak: peak)
            XCTAssertEqual(c.value(at: SRGB.encode(peak)), 1, accuracy: 1e-6, "h \(h) w \(w)")
            XCTAssertLessThan(c.value(at: SRGB.encode(peak * 0.8)), 0.999, "h \(h) w \(w)")
        }
    }

    func testDefaultIsIdentity() {
        let c = ToneCurve(EditSettings())
        XCTAssertTrue(c.isIdentity)
        for x in stride(from: 0.0, through: ToneCurve.maxValue, by: 0.05) {
            XCTAssertEqual(c.value(at: x), x, accuracy: 1e-9)
        }
    }

    func testAlwaysMonotonic() {
        for h in [-1.0, 0, 1] { for s in [-1.0, 0, 1] { for w in [-1.0, 0, 1] { for b in [-1.0, 0, 1] {
            let c = ToneCurve(highlights: h, shadows: s, whites: w, blacks: b)
            var last = -1.0
            for i in 0...2000 {
                let v = c.value(at: Double(i) / 2000 * ToneCurve.maxValue)
                XCTAssertGreaterThanOrEqual(v, last - 1e-9, "h \(h) s \(s) w \(w) b \(b)")
                last = v
            }
        } } } }
    }

    func testHighlightsFoldHeadroomUnderWhite() {
        let c = ToneCurve(highlights: -1, shadows: 0, whites: 0, blacks: 0)
        XCTAssertLessThanOrEqual(c.value(at: ToneCurve.maxValue), 1.0001)
        XCTAssertLessThan(c.value(at: 1), 1)
        XCTAssertEqual(c.value(at: 0.25), 0.25, accuracy: 0.02)
    }

    func testExposureShoulderRollsOffWithoutALedge() {
        var s = EditSettings()
        XCTAssertTrue(ToneCurve(s).isIdentity, "no shoulder at 0 EV")
        s.exposure = 1.5
        let c = ToneCurve(s)
        let end = 1.055 * pow(1.6 * pow(2, 1.5), 1 / 2.4) - 0.055
        XCTAssertEqual(c.value(at: end), 1, accuracy: 1e-6, "reaches white at the brightest data")
        XCTAssertEqual(c.value(at: 0.5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(c.value(at: 0.7), 0.7, accuracy: 1e-9, "below the knee nothing changes")
        // Old white (1.0) lands well below white, and the range above it keeps a usable slope:
        // the top 10 % of output carries the headroom, not a 5 % ledge.
        XCTAssertLessThan(c.value(at: 1.0), 0.92)
        let mid = (1.0 + end) / 2
        XCTAssertLessThan(c.value(at: mid), 0.985)
        for ev in [0.0, 0.3, 1.0, 1.5, 3.0] { for h in [-1.0, 0, 1] { for w in [-1.0, 0, 1] {
            let curve = ToneCurve(highlights: h, shadows: 0, whites: w, blacks: 0, exposure: ev)
            var last = -1.0
            for i in 0...2000 {
                let v = curve.value(at: Double(i) / 2000 * ToneCurve.maxValue)
                XCTAssertGreaterThanOrEqual(v, last - 1e-9, "ev \(ev) h \(h) w \(w)")
                last = v
            }
        } } }
    }

    func testBlacksAndWhites() {
        XCTAssertEqual(ToneCurve(highlights: 0, shadows: 0, whites: 0, blacks: 1).value(at: 0), 0.1, accuracy: 1e-9)
        XCTAssertEqual(ToneCurve(highlights: 0, shadows: 0, whites: 0, blacks: -1).value(at: 0.1), 0, accuracy: 1e-9)
        XCTAssertEqual(ToneCurve(highlights: 0, shadows: 0, whites: 1, blacks: 0).value(at: 0.85), 1, accuracy: 1e-9)
    }

    func testShadowsLiftMidShadows() {
        let c = ToneCurve(highlights: 0, shadows: 1, whites: 0, blacks: 0)
        XCTAssertEqual(c.value(at: 0.25), 0.35, accuracy: 1e-9)
        XCTAssertEqual(c.value(at: 0.5), 0.5, accuracy: 1e-9)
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

    func testRedTargetSitsAtTheUsualAngle() {
        let r = Scopes.targets.first { $0.label == "R" }!.position
        XCTAssertEqual(atan2(r.y, r.x) * 180 / .pi, 103, accuracy: 3)
        XCTAssertLessThan(hypot(r.x, r.y), 1)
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

    func testDefaultFinishChangesNothing() throws {
        let src = try fixture()
        let decoded = try EditRenderer.decode(src, settings: EditSettings())
        let a = leftMean(decoded), b = leftMean(EditRenderer.finish(decoded, settings: EditSettings()))
        XCTAssertEqual(a.x, b.x, accuracy: 1e-4)
        XCTAssertEqual(a.y, b.y, accuracy: 1e-4)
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

    func testDecodedPointUndoesStraightenAndCrop() {
        var s = EditSettings()
        s.straighten = 7
        s.crop = .init(x: 0.2, y: 0.1, width: 0.5, height: 0.6)
        let size = CGSize(width: 600, height: 400)
        // Forward, the way geometry() moves pixels: straighten, then crop.
        let decoded = CGPoint(x: 0.4, y: 0.55)
        let moved = CGPoint(x: decoded.x * 600, y: (1 - decoded.y) * 400)
            .applying(EditRenderer.straightenTransform(extent: CGRect(origin: .zero, size: size), degrees: 7))
        let straight = CGPoint(x: moved.x / 600, y: 1 - moved.y / 400)
        let shown = CGPoint(x: (straight.x - 0.2) / 0.5, y: (straight.y - 0.1) / 0.6)
        let back = EditRenderer.decodedPoint(shown, settings: s, size: size, cropShown: true)
        XCTAssertEqual(back.x, decoded.x, accuracy: 1e-9)
        XCTAssertEqual(back.y, decoded.y, accuracy: 1e-9)
        // The straightened picture still covers the whole frame.
        let t = EditRenderer.straightenTransform(extent: CGRect(origin: .zero, size: size), degrees: 7)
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
    func testVersionOneEditsKeepGlobalHighlightsAndShadows() throws {
        var old = EditSettings.decode(Data(#"{"version":1,"shadows":1}"#.utf8))!
        XCTAssertFalse(old.usesLocalTone)
        XCTAssertEqual(ToneCurve(old).value(at: 0.25), 0.35, accuracy: 1e-9)
        old.version = 2
        XCTAssertEqual(ToneCurve(old).value(at: 0.25), 0.25 + 0.10 * ToneCurve.globalShare, accuracy: 1e-9)
        XCTAssertEqual(EditSettings().version, 8) // 8: face enhance and film looks; still local tone
        XCTAssertTrue(EditSettings().usesLocalTone)
        XCTAssertEqual(EditSettings.decode(Data(#"{"version":2,"dehaze":0.5}"#.utf8))?.dehaze, 0.5)
    }

    func testLocalStopsTargetTheRightTones() {
        XCTAssertEqual(ToneCurve.localStops(highlights: 0, shadows: 1, at: 0.1), 1.4, accuracy: 1e-9)
        XCTAssertEqual(ToneCurve.localStops(highlights: 0, shadows: 1, at: 0.9), 0, accuracy: 1e-9)
        XCTAssertEqual(ToneCurve.localStops(highlights: -1, shadows: 0, at: 0.1), 0, accuracy: 1e-9)
        XCTAssertLessThan(ToneCurve.localStops(highlights: -1, shadows: 0, at: 1.2), -0.9)
    }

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

    func testAnalysisHistogramAndAirlight() throws {
        let a = try EditAnalysis.analyze(try fixture(), settings: EditSettings())
        XCTAssertEqual(a.histogram.reduce(0, +), 1, accuracy: 1e-6)
        XCTAssertGreaterThan(a.airlight.y, 0.3, "the bright third is the haze colour")
    }

    func testLocalShadowsLiftDarkMoreThanBright() throws {
        let src = try fixture()
        let plain = thirds(try EditRenderer.render(src, settings: EditSettings()))
        var s = EditSettings()
        s.shadows = 1
        let lifted = thirds(try EditRenderer.render(src, settings: s))
        XCTAssertGreaterThan(lifted[0] / plain[0], 1.8)
        XCTAssertLessThan(lifted[2] / plain[2], 1.15)
    }

    func testLocalHighlightsLowerBrightOnly() throws {
        let src = try fixture()
        let plain = thirds(try EditRenderer.render(src, settings: EditSettings()))
        var s = EditSettings()
        s.highlights = -1
        let lowered = thirds(try EditRenderer.render(src, settings: s))
        XCTAssertLessThan(lowered[2] / plain[2], 0.8)
        XCTAssertGreaterThan(lowered[0] / plain[0], 0.9)
    }

    func testSmartContrastCurveIsMonotonicAndPinned() throws {
        let a = try EditAnalysis.analyze(try fixture(), settings: EditSettings())
        let tone = ToneCurve(EditSettings())
        let off = a.smartContrastSamples(amount: 0, tone: tone)
        for i in stride(from: 0, to: off.count, by: 3) {
            XCTAssertEqual(Double(off[i]), Double(i / 3) / 1023 * ToneCurve.maxValue, accuracy: 1e-4)
        }
        let on = a.smartContrastSamples(amount: 1, tone: tone)
        XCTAssertEqual(on[0], 0, accuracy: 1e-6)
        var last: Float = -1
        for i in stride(from: 0, to: on.count, by: 3) {
            XCTAssertGreaterThanOrEqual(on[i], last - 1e-6)
            last = on[i]
        }
        // Continuous at white.
        let white = Int(1023 / ToneCurve.maxValue)
        XCTAssertEqual(Double(on[white * 3]), Double(white) / 1023 * ToneCurve.maxValue, accuracy: 0.02)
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
        s.smartContrast = 0.5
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

    /// A region whose tones sit in a narrow band (a face, 0.35…0.5): raising its Contrast
    /// spreads that band apart far more than the old S-curve around its mid-tone did, and stays
    /// monotonic. Edits before version 5 keep the S-curve.
    func testSmartMaskContrastSpreadsTheRegionsOwnTones() throws {
        let lumas = (0..<1000).map { Float(0.35 + 0.15 * Double($0) / 999) }
        let tones = RegionTones(lumas: lumas, weights: [])
        XCTAssertEqual(tones.midtone, 0.425, accuracy: 0.01)
        let smart = EditAnalysis.smartContrastSamples(histogram: tones.histogram, over: 1, amount: 1) { $0 }
        let old = PeopleMask.contrastSamples(amount: 1, pivot: tones.midtone)
        func value(_ s: [Float], at v: Double) -> Double { Double(s[Int(v / ToneCurve.maxValue * 1023) * 3]) }
        let smartSpread = value(smart, at: 0.5) - value(smart, at: 0.35)
        let oldSpread = value(old, at: 0.5) - value(old, at: 0.35)
        XCTAssertGreaterThan(smartSpread, 0.15 * 1.5, "the band spreads")
        XCTAssertGreaterThan(smartSpread, oldSpread * 1.3)
        XCTAssertEqual(value(smart, at: 0), 0, accuracy: 0.005, "black stays")
        var last: Float = -1
        for i in stride(from: 0, to: smart.count, by: 3) {
            XCTAssertGreaterThanOrEqual(smart[i], last - 1e-6)
            last = smart[i]
        }
        XCTAssertTrue(EditSettings().usesSmartMaskContrast)
        XCTAssertFalse(EditSettings.decode(Data(#"{"version":4,"peopleContrast":0.5}"#.utf8))!.usesSmartMaskContrast)
        XCTAssertTrue(EditSettings.decode(Data(#"{"version":4,"peopleContrast":-0.5}"#.utf8))!.usesSmartMaskContrast,
                      "nothing raised: opens as the current version")
        for old in 5...7 { XCTAssertEqual(EditSettings.decode(Data(#"{"version":\#(old)}"#.utf8))?.version, 8) }
        var enhanced = EditSettings(); enhanced.faceSkin = 0.6; enhanced.faceMouth = 0.3
        let round = try XCTUnwrap(EditSettings.decode(try enhanced.encoded()))
        XCTAssertEqual([round.faceSkin, round.faceEyes, round.faceMouth], [0.6, 0, 0.3])
        let early = try XCTUnwrap(EditSettings.decode(Data(#"{"version":6,"faceEnhance":0.5}"#.utf8)))
        XCTAssertEqual([early.faceSkin, early.faceEyes, early.faceMouth], [0.5, 0.5, 0.5], "early single amount")
        let both = try XCTUnwrap(EditSettings.decode(Data(#"{"version":6,"faceEnhance":0.5,"faceSkin":0.2}"#.utf8)))
        XCTAssertEqual([both.faceSkin, both.faceEyes, both.faceMouth], [0.2, 0, 0], "the three win over the early amount")
    }

    func testContrastCurve() {
        let pivot = 0.4
        let up = PeopleMask.contrastSamples(amount: 1, pivot: pivot)
        let flat = PeopleMask.contrastSamples(amount: 0, pivot: pivot)
        func value(_ s: [Float], at v: Double) -> Double { Double(s[Int(v / ToneCurve.maxValue * 1023) * 3]) }
        XCTAssertEqual(value(flat, at: 0.3), 0.3, accuracy: 0.005)
        XCTAssertLessThan(value(up, at: 0.25), 0.25, "darker below the pivot")
        XCTAssertGreaterThan(value(up, at: 0.6), 0.6, "brighter above it")
        XCTAssertEqual(value(up, at: 1.5), 1.5, accuracy: 0.01, "identity above white")
        var last: Float = -1
        for i in stride(from: 0, to: up.count, by: 3) {
            XCTAssertGreaterThanOrEqual(up[i], last - 1e-6)
            last = up[i]
        }
    }

    func testPeopleSettingsRoundTripAndNoPeopleIsHarmless() throws {
        var s = EditSettings()
        s.peopleExposure = 0.5
        s.skinHue = -0.3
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
/// even skin is evened out while fine texture stays.
final class SkinSmoothingTests: XCTestCase {
    private func solid(_ e: CGRect, _ r: Double, _ g: Double, _ b: Double) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: EditRenderer.linearSRGB)!).cropped(to: e)
    }

    func testDeepShadowsSurviveAtNoCut() {
        let e = CGRect(x: 0, y: 0, width: 64, height: 64)
        let skin = solid(e, 1, 1, 1)
        for v in [0.0004, 0.0008, 0.0015, 0.004, 0.02, 0.2] {
            let image = solid(e, v, v * 0.8, v * 0.7)
            let out = EditRenderer.smoothSkin(image, fine: 1, coarse: 4, wide: 12, amount: 1, skin: skin)
            let px = EditRenderer.rgbaFloats(out, bounds: CGRect(x: 32, y: 32, width: 1, height: 1), colorSpace: EditRenderer.linearSRGB)
            XCTAssertEqual(Double(px[0]) / v, 1, accuracy: 0.03, "linear \(v)")
        }
    }

    func testRedBlotchEvenedTextureKept() {
        let e = CGRect(x: 0, y: 0, width: 200, height: 200)
        // Even skin with a fine checker (pore-like texture) and a redder blotch in the middle.
        var px = [Float](repeating: 0, count: 200 * 200 * 4)
        for y in 0..<200 { for x in 0..<200 {
            let i = (y * 200 + x) * 4, texture: Float = (x + y) % 2 == 0 ? 1.03 : 0.97
            let blotch: Float = hypot(Float(x - 100), Float(y - 100)) < 18 ? 1 : 0
            px[i] = 0.30 * texture * (1 + 0.15 * blotch); px[i + 1] = 0.20 * texture; px[i + 2] = 0.16 * texture; px[i + 3] = 1
        } }
        let image = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: 200 * 16, size: e.size,
                            format: .RGBAf, colorSpace: EditRenderer.linearSRGB)
        let out = EditRenderer.smoothSkin(image, fine: 1, coarse: 7, wide: 24, amount: 1, skin: solid(e, 1, 1, 1))
        let a = EditRenderer.rgbaFloats(image, bounds: e, colorSpace: EditRenderer.linearSRGB)
        let b = EditRenderer.rgbaFloats(out, bounds: e, colorSpace: EditRenderer.linearSRGB)
        func redShare(_ p: [Float], _ x: Int, _ y: Int) -> Float { let i = (y * 200 + x) * 4; return p[i] / (p[i] + p[i + 1] + p[i + 2]) }
        let before = redShare(a, 100, 100) - redShare(a, 160, 160), after = redShare(b, 100, 100) - redShare(b, 160, 160)
        XCTAssertLessThan(after, before * 0.6, "blotch's redness reduced")
        func texture(_ p: [Float]) -> Float { abs(p[(160 * 200 + 160) * 4 + 1] - p[(160 * 200 + 161) * 4 + 1]) }
        XCTAssertGreaterThan(texture(b), texture(a) * 0.9, "fine texture kept")
    }
}
