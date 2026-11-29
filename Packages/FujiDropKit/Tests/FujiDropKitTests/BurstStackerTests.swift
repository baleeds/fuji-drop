@testable import FujiDropKit
import simd
import XCTest

/// Synthetic bursts: one scene with fresh noise per frame should average back towards the
/// scene, except where a frame disagrees with the reference (motion, clipping, exposure).
final class BurstStackerTests: XCTestCase {
    let w = 192, h = 128
    let sigma: Float = 0.01

    /// White-balanced scene, 0…1 of clip: gentle texture in the mid-tones.
    func scene(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let v = 0.25 + 0.1 * sin(Float(x) / 7) * cos(Float(y) / 5)
        return SIMD3(v * 1.1, v, v * 0.9)
    }

    /// Deterministic Gaussian noise (LCG + Box–Muller).
    struct Noise {
        var state: UInt64
        mutating func uniform() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Float(state >> 40) + 0.5) / Float(1 << 24)
        }
        mutating func gaussian() -> Float {
            let u = uniform(), v = uniform()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
    }

    /// One frame: the scene times `gain`, plus noise, with `square` (x, y, size) painted at
    /// `value` if given.
    func frame(seed: UInt64, gain: Float = 1, noise: Bool = true,
               square: (x: Int, y: Int, size: Int, value: Float)? = nil) -> XTransImage {
        var rng = Noise(state: seed)
        var px = [UInt16](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                var s = scene(x, y)
                if let q = square, x >= q.x, x < q.x + q.size, y >= q.y, y < q.y + q.size { s = SIMD3(repeating: q.value) }
                for c in 0..<3 {
                    let n = noise ? rng.gaussian() * sigma * (s[c] / 0.25).squareRoot() : 0
                    px[(y * w + x) * 3 + c] = UInt16(min(max((s[c] * gain + n) * 65535, 0), 65535).rounded())
                }
            }
        }
        let e = Exposure(time: 1.0 / 60, fNumber: 2, iso: 3200, bias: 0)
        return XTransImage(width: w, height: h, pixels: px, wb: [2, 1, 1.5], camXYZ: [Float](repeating: 0.3, count: 9),
                           make: "FUJIFILM", model: "X-T1", exposure: e)
    }

    func options() -> BurstStacker.Options {
        var o = BurstStacker.Options()
        o.align = false
        return o
    }

    /// RMS difference from the scene (green), 0…1 of clip, inside `rect` or everywhere.
    func error(_ image: XTransImage, excluding square: (x: Int, y: Int, size: Int)? = nil) -> Float {
        var sum: Float = 0, n: Float = 0
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                if let q = square, x >= q.x - 10, x < q.x + q.size + 10, y >= q.y - 10, y < q.y + q.size + 10 { continue }
                let d = Float(image.pixels[(y * w + x) * 3 + 1]) / 65535 - scene(x, y).y
                sum += d * d
                n += 1
            }
        }
        return (sum / n).squareRoot()
    }

    func testFourFramesHalveTheNoise() throws {
        let frames = (0..<4).map { frame(seed: UInt64($0) + 1) }
        let stacked = try BurstStacker.stack(frames, reference: 1, options: options())
        let before = error(frames[1]), after = error(stacked.image)
        XCTAssertLessThan(after, before * 0.6, "noise \(before) → \(after)")
        XCTAssertEqual(stacked.framesUsed, 4)
        XCTAssertGreaterThan(stacked.averageFrames, 3.8)
        XCTAssertEqual(stacked.crop.width, w)
    }

    func testIdenticalFramesAreUnchanged() throws {
        let frames = (0..<3).map { _ in frame(seed: 1, noise: false) }
        let stacked = try BurstStacker.stack(frames, reference: 0, options: options())
        XCTAssertEqual(stacked.image.pixels, frames[0].pixels)
    }

    /// Something that moved in one frame isn't blended in: the stack keeps the scene there.
    func testMovingObjectIsLeftOut() throws {
        let square = (x: 80, y: 40, size: 40)
        var frames = (0..<4).map { frame(seed: UInt64($0) + 10) }
        frames[2] = frame(seed: 99, square: (square.x, square.y, square.size, 0.6))
        let stacked = try BurstStacker.stack(frames, reference: 0, options: options())
        var worst: Float = 0
        for y in square.y..<(square.y + square.size) {
            for x in square.x..<(square.x + square.size) {
                let v = Float(stacked.image.pixels[(y * w + x) * 3 + 1]) / 65535
                worst = max(worst, abs(v - scene(x, y).y))
            }
        }
        // Noise alone stays within ~5σ of the scene; a blended square would be ~0.09 off.
        XCTAssertLessThan(worst, 0.05)
        // Elsewhere all four frames still count.
        XCTAssertLessThan(error(stacked.image, excluding: square), error(frames[0], excluding: square) * 0.65)
    }

    /// A frame a stop brighter (auto ISO jumped) is left out rather than averaged.
    func testFrameAtAnotherExposureIsLeftOut() throws {
        let frames = [frame(seed: 1), frame(seed: 2), frame(seed: 3, gain: 2)]
        let stacked = try BurstStacker.stack(frames, reference: 0, options: options())
        XCTAssertEqual(stacked.framesUsed, 2)
    }

    /// A small exposure drift is measured and corrected, not left out.
    func testSmallDriftIsCorrected() throws {
        let frames = [frame(seed: 1), frame(seed: 2, gain: 1.15), frame(seed: 3, gain: 0.9)]
        let stacked = try BurstStacker.stack(frames, reference: 0, options: options())
        XCTAssertEqual(stacked.framesUsed, 3)
        XCTAssertLessThan(error(stacked.image), error(frames[0]) * 0.75)
    }

    func testNeedsTwoFrames() {
        XCTAssertThrowsError(try BurstStacker.stack([frame(seed: 1)], reference: 0, options: options()))
    }

    func testRobustSigmaIgnoresOutliers() {
        var values = (0..<1000).map { Float(($0 % 21) - 10) / 10 } // uniform −1…1
        values += [Float](repeating: 50, count: 100)              // 9 % outliers
        let s = BurstStacker.robustSigma(values)
        XCTAssertGreaterThan(s, 0.6)
        XCTAssertLessThan(s, 1.0)
    }
}

final class BurstFinderTests: XCTestCase {
    struct F {
        let t: Double
        let ev: Double
        let bias: Double
    }

    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func find(_ frames: [F], around i: Int, finder: BurstFinder = BurstFinder()) -> [Int]? {
        finder.frames(around: i, in: frames, date: { self.start.addingTimeInterval($0.t) }, exposure: { f in
            // ev = log2(N²/t) − log2(ISO/100) with N = 2, ISO 100: t = 4 / 2^ev.
            Exposure(time: 4 / pow(2, f.ev), fNumber: 2, iso: 100, bias: f.bias)
        })
    }

    func testBurstAtOneExposure() {
        let frames = (0..<4).map { F(t: Double($0) * 0.2, ev: 8, bias: 0) }
        XCTAssertEqual(find(frames, around: 2), [0, 1, 2, 3])
    }

    func testSingleFrameIsNoBurst() {
        let frames = [F(t: 0, ev: 8, bias: 0), F(t: 30, ev: 8, bias: 0)]
        XCTAssertNil(find(frames, around: 0))
    }

    func testStopsAtAnExposureChange() {
        let frames = [F(t: 0, ev: 6, bias: 0), F(t: 0.2, ev: 8, bias: 0), F(t: 0.4, ev: 8.2, bias: 0), F(t: 0.6, ev: 9, bias: 0)]
        XCTAssertEqual(find(frames, around: 1), [1, 2])
    }

    func testBracketIsNoBurst() {
        let frames = [F(t: 0, ev: 9, bias: -1), F(t: 0.2, ev: 8, bias: 0), F(t: 0.4, ev: 7, bias: 1)]
        XCTAssertNil(find(frames, around: 1))
    }

    func testStopsAtAGap() {
        let frames = [F(t: 0, ev: 8, bias: 0), F(t: 0.3, ev: 8, bias: 0), F(t: 10, ev: 8, bias: 0)]
        XCTAssertEqual(find(frames, around: 1), [0, 1])
    }

    func testLongBurstKeepsTheNearestFrames() {
        let frames = (0..<12).map { F(t: Double($0) * 0.125, ev: 8, bias: 0) }
        XCTAssertEqual(find(frames, around: 1), [0, 1, 2, 3, 4])
        XCTAssertEqual(find(frames, around: 6), [4, 5, 6, 7, 8])
        XCTAssertEqual(find(frames, around: 11), [7, 8, 9, 10, 11])
    }
}

final class NoiseTuningTests: XCTestCase {
    func testBaseISOIsAppleDefault() {
        XCTAssertEqual(NoiseTuning.start(iso: 200), NoiseTuning.appleDefault)
        XCTAssertEqual(NoiseTuning.start(iso: nil), NoiseTuning.appleDefault)
    }

    func testRowsAreHitExactly() {
        XCTAssertEqual(NoiseTuning.start(iso: 3200).luminance, 0.45, accuracy: 1e-9)
        XCTAssertEqual(NoiseTuning.start(iso: 25600), NoiseTuning.start(iso: 6400))
    }

    /// Between rows, in stops: ISO 1100 is about halfway between 800 and 1600 on a log scale
    /// (log2(1100/800) ≈ 0.46).
    func testInterpolatesInStops() {
        let n = NoiseTuning.start(iso: 1131) // half a stop above 800
        XCTAssertEqual(n.luminance, 0.225, accuracy: 0.002)
    }

    func testMoreNoiseReductionAndLessSharpeningAsISORises() {
        var last = NoiseTuning.start(iso: 100)
        for iso in stride(from: 200.0, through: 12800, by: 100) {
            let n = NoiseTuning.start(iso: iso)
            XCTAssertGreaterThanOrEqual(n.luminance, last.luminance)
            XCTAssertGreaterThanOrEqual(n.color, last.color)
            XCTAssertLessThanOrEqual(n.sharpness, last.sharpness)
            last = n
        }
    }
}
