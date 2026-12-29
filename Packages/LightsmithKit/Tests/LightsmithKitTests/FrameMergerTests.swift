@testable import LightsmithKit
import simd
import XCTest

/// Synthetic brackets: one linear scene, captured at several exposures with clipping, should
/// merge back into the scene.
final class FrameMergerTests: XCTestCase {
    let w = 192, h = 128
    let wb: [Float] = [2.0, 1.0, 1.5]

    /// Camera-native scene: a smooth horizontal ramp over 9 stops with a little colour, so
    /// every clip boundary of every frame crosses it.
    func scene(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let t = Float(x) / Float(w - 1)
        let v = 0.004 * pow(2, 9 * t)  // 0.004 … 2.0 (twice the reference's clip)
        let tint = 1 + 0.1 * sin(Float(y) / 9)
        return SIMD3(v * tint, v, v / tint)
    }

    /// A frame `stops` brighter than the reference: what the sensor records, white-balanced
    /// and clipped as LibRaw delivers it.
    func frame(stops: Float, shift: (Int, Int) = (0, 0)) -> XTransImage {
        var px = [UInt16](repeating: 0, count: w * h * 3)
        let gain = pow(2, stops)
        for y in 0..<h {
            for x in 0..<w {
                // Content shifted right/down by `shift`.
                let s = scene(min(max(x - shift.0, 0), w - 1), min(max(y - shift.1, 0), h - 1)) * gain
                for c in 0..<3 {
                    px[(y * w + x) * 3 + c] = UInt16(min(max(s[c] * wb[c] * 65535, 0), 65535).rounded())
                }
            }
        }
        let e = Exposure(time: Double(gain) / 125, fNumber: 8, iso: 200, bias: Double(stops))
        return XTransImage(width: w, height: h, pixels: px, wb: wb, camXYZ: [Float](repeating: 0.3, count: 9),
                           make: "FUJIFILM", model: "X-T1", exposure: e)
    }

    func options() -> FrameMerger.Options {
        var o = FrameMerger.Options()
        o.align = false
        o.cleanup = false
        return o
    }

    /// Worst relative error against the scene where the darkest frame isn't clipped.
    func check(_ m: MergedImage, darkest: Float, file: StaticString = #filePath, line: UInt = #line) {
        var worst: Float = 0
        for y in 0..<h {
            for x in 0..<w {
                let s = scene(x, y)
                guard (s * pow(2, darkest) * SIMD3(wb[0], wb[1], wb[2])).max() < 0.9 else { continue }
                for c in 0..<3 {
                    let v = Float(m.pixels[(y * w + x) * 3 + c]) * m.scale
                    worst = max(worst, abs(v - s[c]) / s[c])
                }
            }
        }
        XCTAssertLessThan(worst, 0.01, file: file, line: line)
    }

    func testOneStopBracketReconstructsTheScene() throws {
        let m = try FrameMerger.merge([frame(stops: 0), frame(stops: 1), frame(stops: -1)], reference: 0, options: options())
        check(m, darkest: -1)
        XCTAssertEqual(m.image.crop.width, w)
    }

    func testTwoStopBracketReconstructsTheScene() throws {
        let m = try FrameMerger.merge([frame(stops: -2), frame(stops: 0), frame(stops: 2)], reference: 1, options: options())
        check(m, darkest: -2)
    }

    /// No seams: along the ramp, neighbouring pixels never jump more than the ramp itself
    /// does (each pixel is 9/191 stop brighter than the last).
    func testNoSeamsAtClipBoundaries() throws {
        let m = try FrameMerger.merge([frame(stops: -2), frame(stops: 0), frame(stops: 2)], reference: 1, options: options())
        let step = pow(2, Float(9) / Float(w - 1))
        for y in stride(from: 0, to: h, by: 7) {
            for x in 1..<w {
                let a = Float(m.pixels[(y * w + x - 1) * 3 + 1]), b = Float(m.pixels[(y * w + x) * 3 + 1])
                guard a > 0 else { continue }
                XCTAssertEqual(b / a, step, accuracy: 0.01, "x \(x) y \(y)")
            }
        }
    }

    /// A moving object in one frame is dropped there instead of leaving a ghost.
    func testGhostIsRemoved() throws {
        var bright = frame(stops: 1)
        // Something dark passes through the bright frame only.
        for y in 40..<80 {
            for x in 20..<60 { for c in 0..<3 { bright.pixels[(y * w + x) * 3 + c] = 50 } }
        }
        let m = try FrameMerger.merge([frame(stops: 0), bright, frame(stops: -1)], reference: 0, options: options())
        let x = 40, y = 60, s = scene(x, y)
        XCTAssertEqual(Float(m.pixels[(y * w + x) * 3 + 1]) * m.scale, s.y, accuracy: s.y * 0.02)
    }

    /// A subject that changed a little between frames (0.3 stop, far beyond the noise) isn't
    /// blended in: blending it left skin blotchy.
    func testSubjectThatChangedIsNotBlended() throws {
        var bright = frame(stops: 1)
        // A 0.3-stop change in the midtones.
        for y in 40..<80 {
            for x in 120..<160 { for c in 0..<3 { bright.pixels[(y * w + x) * 3 + c] = UInt16(min(65535, Double(bright.pixels[(y * w + x) * 3 + c]) * 1.23)) } }
        }
        let m = try FrameMerger.merge([frame(stops: 0), bright, frame(stops: -1)], reference: 0, options: options())
        let x = 140, y = 60, s = scene(x, y)
        XCTAssertGreaterThan(s.y, 0.07) // a midtone: within 4 stops of clip
        XCTAssertEqual(Float(m.pixels[(y * w + x) * 3 + 1]) * m.scale, s.y, accuracy: s.y * 0.005)
    }

    /// A ghost that only changes colour (a leg over ferns, same brightness) is caught too.
    func testColourOnlyGhostIsRemoved() throws {
        var bright = frame(stops: 1)
        for y in 40..<80 {
            for x in 20..<60 {
                let i = (y * w + x) * 3
                // Same luminance (R + 2G + B), colour moved from red to blue.
                let r = bright.pixels[i], b = bright.pixels[i + 2]
                bright.pixels[i] = UInt16(Double(r) * 0.4)
                bright.pixels[i + 2] = UInt16(min(65535, Double(b) + Double(r) * 0.6))
            }
        }
        let m = try FrameMerger.merge([frame(stops: 0), bright, frame(stops: -1)], reference: 0, options: options())
        let x = 40, y = 60, s = scene(x, y)
        XCTAssertEqual(Float(m.pixels[(y * w + x) * 3]) * m.scale, s.x, accuracy: s.x * 0.02)
    }

    /// The brightest merged value is 1 and `scale` says what that is.
    func testOutputIsNormalized() throws {
        let m = try FrameMerger.merge([frame(stops: 0), frame(stops: 1), frame(stops: -1)], reference: 0, options: options())
        let peak = m.pixels.map(Float.init).max() ?? 0
        XCTAssertEqual(peak, 1, accuracy: 0.001)
        XCTAssertGreaterThan(m.scale, 1)
    }

    /// With the colour cleanup on, no channel ends up above 1 (the DNG's WhiteLevel): the peak
    /// is measured after the cleanup, which can raise a single channel.
    func testNoChannelAboveOneAfterCleanup() throws {
        var o = options()
        o.cleanup = true
        var bright = frame(stops: -1)
        // A saturated colour speck at the brightest end of the ramp.
        let i = (60 * w + w - 3) * 3
        bright.pixels[i] = 60000; bright.pixels[i + 1] = 2000; bright.pixels[i + 2] = 60000
        let m = try FrameMerger.merge([frame(stops: 0), bright, frame(stops: -2)], reference: 0, options: o)
        XCTAssertLessThanOrEqual(m.pixels.map(Float.init).max() ?? 2, 1)
    }

    /// A wild homography (Vision failing) never yields a broken crop.
    func testCoverageSurvivesWildHomographies() {
        let shift = simd_float3x3(rows: [SIMD3(1, 0, 3000), SIMD3(0, 1, 0), SIMD3(0, 0, 1)])
        let degenerate = simd_float3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0.01, 0, 0)])
        let nan = simd_float3x3(rows: [SIMD3(.nan, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)])
        for m in [shift, degenerate, nan] {
            let c = HDRMerger.coverage([nil, m], width: 400, height: 300)
            XCTAssertTrue(c.x >= 0 && c.y >= 0 && c.width >= 2 && c.height >= 2)
            XCTAssertLessThanOrEqual(c.x + c.width, 400)
            XCTAssertLessThanOrEqual(c.y + c.height, 300)
        }
        let small = simd_float3x3(rows: [SIMD3(1, 0, 6), SIMD3(0, 1, -4), SIMD3(0, 0, 1)])
        let c = HDRMerger.coverage([nil, small], width: 400, height: 300)
        XCTAssertLessThan(c.width, 400)
        XCTAssertGreaterThan(c.width, 380)
        XCTAssertEqual(HDRMerger.maxShift(degenerate, width: 400, height: 300), .infinity)
    }

    func testRejectsMismatchedFrames() {
        let small = XTransImage(width: 4, height: 4, pixels: [UInt16](repeating: 0, count: 48), wb: wb,
                                camXYZ: [], exposure: Exposure(time: 0.01, fNumber: 8, iso: 200, bias: 0))
        XCTAssertThrowsError(try FrameMerger.merge([frame(stops: 0), small], reference: 0))
        XCTAssertThrowsError(try FrameMerger.merge([frame(stops: 0)], reference: 0))
    }

    // MARK: Colour cleanup

    func testCleanupKeepsFlatColourAndLuminance() {
        let n = 32
        let rgb = [Float]((0..<n * n).flatMap { _ in [0.2, 0.3, 0.1] as [Float] })
        let out = ColorCleanup.clean(rgb.map { Float16($0) }, width: n, height: n, whiteBalance: [1, 1, 1])
        for i in stride(from: 0, to: out.count, by: 3) {
            XCTAssertEqual(Float(out[i]), 0.2, accuracy: 0.002)
            XCTAssertEqual(Float(out[i + 1]), 0.3, accuracy: 0.002)
            XCTAssertEqual(Float(out[i + 2]), 0.1, accuracy: 0.002)
        }
    }

    func testCleanupRemovesIsolatedFalseColour() {
        let n = 32
        var rgb = [Float](repeating: 0.25, count: n * n * 3)
        let i = (16 * n + 16) * 3
        rgb[i] = 0.5; rgb[i + 1] = 0.1; rgb[i + 2] = 0.5 // a magenta speck in grey
        let out = ColorCleanup.clean(rgb.map { Float16($0) }, width: n, height: n, whiteBalance: [1, 1, 1])
        let r = Float(out[i]), g = Float(out[i + 1]), b = Float(out[i + 2])
        XCTAssertEqual(r, g, accuracy: 0.01)
        XCTAssertEqual(g, b, accuracy: 0.01)
        // Its luminance is kept.
        let lum = { (r: Float, g: Float, b: Float) in 0.2126 * r + 0.7152 * g + 0.0722 * b }
        XCTAssertEqual(lum(r, g, b), lum(0.5, 0.1, 0.5), accuracy: 0.002)
    }

    func testCleanupStripsMatchAcrossBoundaries() {
        // Taller than two strips (64 rows), with detail crossing their edges: an input that's
        // symmetric about row 75 stays symmetric, which it wouldn't if strips were stitched
        // wrongly (rows 64 and 128 aren't mirror images). Rows near the image edge are left
        // out: row 0 has no mirror row.
        let n = 40, hh = 150
        var rgb = [Float](repeating: 0, count: n * hh * 3)
        for y in 0..<hh {
            for x in 0..<n {
                let d = Float(abs(y - hh / 2)) + Float(x)
                rgb[(y * n + x) * 3] = 0.2 + 0.1 * sin(d)
                rgb[(y * n + x) * 3 + 1] = 0.2 + 0.1 * cos(d * 1.3)
                rgb[(y * n + x) * 3 + 2] = 0.2
            }
        }
        let out = ColorCleanup.clean(rgb.map { Float16($0) }, width: n, height: hh, whiteBalance: [1, 1, 1])
        for y in 5..<hh / 2 {
            for x in 0..<n {
                let a = (y * n + x) * 3, b = ((hh - y) * n + x) * 3
                XCTAssertEqual(Float(out[a]), Float(out[b]), accuracy: 1e-3, "row \(y)")
            }
        }
    }
}

final class MedianNetworkTests: XCTestCase {
    /// The pruned network gives the true median of 25 values, 8 lanes at a time.
    // MARK: Warped sampling

    /// A frame of vertical stripes, `period` pixels apart, the same in every channel.
    func stripes(width: Int, height: Int, period: Float) -> [UInt16] {
        var px = [UInt16](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let v = UInt16((30000 + 20000 * cos(2 * Float.pi * Float(x) / period)).rounded())
                for c in 0..<3 { px[(y * width + x) * 3 + c] = v }
            }
        }
        return px
    }

    /// A warp that samples `dx` pixels to the right.
    func shift(_ dx: Float) -> FrameWarp {
        FrameWarp(homography: simd_float3x3(rows: [SIMD3(1, 0, dx), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]), flow: nil)
    }

    /// Detail at a quarter cycle per pixel survives a half-pixel warp: bilinear kept 71 % of its
    /// contrast, Catmull-Rom 88 %, in phase.
    func testHalfPixelWarpKeepsDetail() {
        let width = 64, height = 4, period: Float = 4
        let px = stripes(width: width, height: height, period: period)
        var a: Float = 0, b: Float = 0
        px.withUnsafeBufferPointer { px in
            // Whole periods, clear of the edges.
            for x in 8..<(width - 8) {
                let v = HDRMerger.sample(px, width, height, shift(0.5), x, 1)!
                XCTAssertEqual(v.x, v.y); XCTAssertEqual(v.y, v.z)
                let phase = 2 * Float.pi * (Float(x) + 0.5) / period
                a += (v.y - 30000) * cos(phase)
                b += (v.y - 30000) * sin(phase)
            }
        }
        let n = Float(width - 16)
        let kept = (2 * a / n) / 20000, quadrature = (2 * b / n) / 20000
        XCTAssertEqual(kept, 0.884, accuracy: 0.01, "contrast kept at ¼ cycle per pixel")
        XCTAssertEqual(quadrature, 0, accuracy: 0.01, "no shift beyond the warp's")
    }

    /// At whole pixels the warp copies pixels exactly; flat light stays flat.
    func testWarpIsExactAtWholePixelsAndFlatStaysFlat() {
        let width = 32, height = 8
        let px = stripes(width: width, height: height, period: 5)
        let flat = [UInt16](repeating: 12345, count: width * height * 3)
        px.withUnsafeBufferPointer { px in
            flat.withUnsafeBufferPointer { flat in
                for x in 2..<(width - 4) {
                    let v = HDRMerger.sample(px, width, height, shift(2), x, 3)!
                    XCTAssertEqual(v.y, Float(px[(3 * width + x + 2) * 3 + 1]))
                    let f = HDRMerger.sample(flat, width, height, shift(0.37), x, 3)!
                    XCTAssertEqual(f.y, 12345, accuracy: 0.05)
                }
                XCTAssertNil(HDRMerger.sample(px, width, height, shift(0.5), width - 1, 0), "outside the frame")
            }
        }
    }

    func testMedianNetworkMatchesSorting() {
        var rng = SystemRandomNumberGenerator()
        for trial in 0..<2000 {
            var lanes = [[Float]](repeating: [], count: 8)
            for l in 0..<8 {
                // Mix of random, duplicated and sorted/reversed inputs.
                switch (trial + l) % 4 {
                case 0: lanes[l] = (0..<25).map { _ in Float.random(in: -5...5, using: &rng) }
                case 1: lanes[l] = (0..<25).map { _ in Float(Int.random(in: 0...3, using: &rng)) }
                case 2: lanes[l] = (0..<25).map(Float.init)
                default: lanes[l] = (0..<25).map { Float(25 - $0) }
                }
            }
            var v = (0..<25).map { k in SIMD8<Float>((0..<8).map { lanes[$0][k] }) }
            let m = v.withUnsafeMutableBufferPointer { ColorCleanup.median25($0.baseAddress!) }
            for l in 0..<8 { XCTAssertEqual(m[l], lanes[l].sorted()[12]) }
        }
        XCTAssertLessThan(ColorCleanup.medianNetwork.count, 200)
    }
}
