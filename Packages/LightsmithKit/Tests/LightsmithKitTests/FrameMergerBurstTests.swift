@testable import LightsmithKit
import simd
import XCTest

/// Synthetic bursts and noisy brackets: one scene with fresh noise per frame should average
/// back towards the scene, except where a frame disagrees with the reference (motion,
/// clipping, exposure).
final class FrameMergerBurstTests: XCTestCase {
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

    /// One frame: the scene times `gain`, plus shot noise (for a frame that gathered `light`×
    /// the reference's), with `square` (x, y, size) painted at `value` if given. `stops`: the
    /// exposure EXIF records, relative to the reference.
    func frame(seed: UInt64, gain: Float = 1, stops: Double = 0, noise: Bool = true,
               square: (x: Int, y: Int, size: Int, value: Float)? = nil) -> XTransImage {
        var rng = Noise(state: seed)
        var px = [UInt16](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                var s = scene(x, y)
                if let q = square, x >= q.x, x < q.x + q.size, y >= q.y, y < q.y + q.size { s = SIMD3(repeating: q.value) }
                for c in 0..<3 {
                    // Shot noise grows with √(signal recorded): σ at 0.25 of clip.
                    let n = noise ? rng.gaussian() * sigma * (s[c] * gain / 0.25).squareRoot() : 0
                    px[(y * w + x) * 3 + c] = UInt16(min(max((s[c] * gain + n) * 65535, 0), 65535).rounded())
                }
            }
        }
        let e = Exposure(time: pow(2, stops) / 60, fNumber: 2, iso: 3200, bias: stops)
        return XTransImage(width: w, height: h, pixels: px, wb: [2, 1, 1.5], camXYZ: [Float](repeating: 0.3, count: 9),
                           make: "FUJIFILM", model: "X-T1", exposure: e)
    }

    func options() -> FrameMerger.Options {
        var o = FrameMerger.Options()
        o.align = false
        o.cleanup = false
        return o
    }

    /// Green, 0…1 of the reference's clip, of a frame (white-balanced, green's multiplier is 1)
    /// or a merge (camera-native half floats × scale).
    func green(_ f: XTransImage, _ x: Int, _ y: Int) -> Float { Float(f.pixels[(y * w + x) * 3 + 1]) / 65535 }
    func green(_ m: MergedImage, _ x: Int, _ y: Int) -> Float { Float(m.pixels[(y * w + x) * 3 + 1]) * m.scale }

    /// RMS difference from the scene (green), 0…1 of clip, outside `square` (with a margin).
    func error(_ value: (Int, Int) -> Float, excluding square: (x: Int, y: Int, size: Int)? = nil) -> Float {
        var sum: Float = 0, n: Float = 0
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                if let q = square, x >= q.x - 10, x < q.x + q.size + 10, y >= q.y - 10, y < q.y + q.size + 10 { continue }
                let d = value(x, y) - scene(x, y).y
                sum += d * d
                n += 1
            }
        }
        return (sum / n).squareRoot()
    }

    func testFourFramesHalveTheNoise() throws {
        let frames = (0..<4).map { frame(seed: UInt64($0) + 1) }
        let m = try FrameMerger.merge(frames, reference: 1, options: options())
        let before = error { green(frames[1], $0, $1) }, after = error { green(m, $0, $1) }
        XCTAssertLessThan(after, before * 0.6, "noise \(before) → \(after)")
        XCTAssertEqual(m.framesUsed, 4)
        XCTAssertGreaterThan(m.averageLight, 3.8)
        XCTAssertEqual(m.rangeStops, 0)
        XCTAssertEqual(m.image.crop.width, w)
    }

    func testIdenticalFramesAreUnchanged() throws {
        let frames = (0..<3).map { _ in frame(seed: 1, noise: false) }
        let m = try FrameMerger.merge(frames, reference: 0, options: options())
        for (x, y) in [(10, 10), (100, 60), (180, 120)] {
            XCTAssertEqual(green(m, x, y), green(frames[0], x, y), accuracy: 0.002)
        }
    }

    /// A noisy −1/0/+1 bracket: every frame counts in the midtones, by the light it gathered
    /// (0.5 + 1 + 2 = 3.5 reference frames, noise ÷ 1.9), where the anchored HDR merge used
    /// the reference alone.
    func testBracketLowersMidtoneNoise() throws {
        let frames = [frame(seed: 1), frame(seed: 2, gain: 0.5, stops: -1), frame(seed: 3, gain: 2, stops: 1)]
        let m = try FrameMerger.merge(frames, reference: 0, options: options())
        let before = error { green(frames[0], $0, $1) }, after = error { green(m, $0, $1) }
        print(String(format: "bracket noise %.5f → %.5f (÷ %.2f), light %.2f", before, after, before / after, m.averageLight))
        XCTAssertLessThan(after, before * 0.65, "noise \(before) → \(after)")
        XCTAssertEqual(m.framesUsed, 3)
        XCTAssertGreaterThan(m.averageLight, 3)
        XCTAssertEqual(m.rangeStops, 2, accuracy: 0.01)
    }

    /// Something that moved in the brighter frame of a bracket isn't blended in.
    func testMovingObjectInABracketIsLeftOut() throws {
        let square = (x: 80, y: 40, size: 40)
        let frames = [frame(seed: 1), frame(seed: 2, gain: 0.5, stops: -1),
                      frame(seed: 3, gain: 2, stops: 1, square: (square.x, square.y, square.size, 0.3))]
        let m = try FrameMerger.merge(frames, reference: 0, options: options())
        var worst: Float = 0
        for y in square.y..<(square.y + square.size) {
            for x in square.x..<(square.x + square.size) { worst = max(worst, abs(green(m, x, y) - scene(x, y).y)) }
        }
        XCTAssertLessThan(worst, 0.05)
    }

    /// Something that moved in one frame isn't blended in: the stack keeps the scene there.
    func testMovingObjectIsLeftOut() throws {
        let square = (x: 80, y: 40, size: 40)
        var frames = (0..<4).map { frame(seed: UInt64($0) + 10) }
        frames[2] = frame(seed: 99, square: (square.x, square.y, square.size, 0.6))
        let m = try FrameMerger.merge(frames, reference: 0, options: options())
        var worst: Float = 0
        for y in square.y..<(square.y + square.size) {
            for x in square.x..<(square.x + square.size) { worst = max(worst, abs(green(m, x, y) - scene(x, y).y)) }
        }
        // Noise alone stays within ~5σ of the scene; a blended square would be ~0.09 off.
        XCTAssertLessThan(worst, 0.05)
        // Elsewhere all four frames still count.
        XCTAssertLessThan(error({ green(m, $0, $1) }, excluding: square),
                          error({ green(frames[0], $0, $1) }, excluding: square) * 0.65)
    }

    /// A frame a stop brighter than its EXIF says (auto ISO jumped unrecorded) is left out
    /// rather than averaged.
    func testFrameAtAnotherExposureIsLeftOut() throws {
        let frames = [frame(seed: 1), frame(seed: 2), frame(seed: 3, gain: 2)]
        let m = try FrameMerger.merge(frames, reference: 0, options: options())
        XCTAssertEqual(m.framesUsed, 2)
    }

    /// A small exposure drift is measured and corrected, not left out.
    func testSmallDriftIsCorrected() throws {
        let frames = [frame(seed: 1), frame(seed: 2, gain: 1.15), frame(seed: 3, gain: 0.9)]
        let m = try FrameMerger.merge(frames, reference: 0, options: options())
        XCTAssertEqual(m.framesUsed, 3)
        XCTAssertLessThan(error { green(m, $0, $1) }, error { green(frames[0], $0, $1) } * 0.75)
    }

    /// Where the reference is clipped, the darker frames carry the highlights, and two of them
    /// average: their noise is judged at their own (higher) level, not the reference's.
    func testDarkerFramesAverageInClippedHighlights() throws {
        // Reference at 4× the scene (clipped everywhere), two frames a stop darker at 2×.
        let frames = [frame(seed: 1, gain: 4), frame(seed: 2, gain: 2, stops: -1), frame(seed: 3, gain: 2, stops: -1)]
        let m = try FrameMerger.merge(frames, reference: 0, options: options())
        var single: Float = 0, merged: Float = 0, count: Float = 0
        for y in 4..<(h - 4) {
            for x in 4..<(w - 4) {
                let truth = scene(x, y).y * 4
                let a = green(frames[1], x, y) * 2 - truth, b = green(m, x, y) - truth
                single += a * a; merged += b * b; count += 1
            }
        }
        let before = (single / count).squareRoot(), after = (merged / count).squareRoot()
        XCTAssertLessThan(after, before * 0.8, "highlight noise \(before) → \(after)")
    }

    /// Nothing to merge when every other frame is left out: an error, not a "merged" copy of
    /// the reference.
    func testNothingMatchedThrows() {
        XCTAssertThrowsError(try FrameMerger.merge([frame(seed: 1), frame(seed: 2, gain: 2)], reference: 0, options: options()))
    }

    func testNeedsTwoFrames() {
        XCTAssertThrowsError(try FrameMerger.merge([frame(seed: 1)], reference: 0, options: options()))
    }

    func testRobustSigmaIgnoresOutliers() {
        var values = (0..<1000).map { Float(($0 % 21) - 10) / 10 } // uniform −1…1
        values += [Float](repeating: 50, count: 100)              // 9 % outliers
        let s = FrameMerger.robustSigma(values)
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

    static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    static func date(_ f: F) -> Date? { start.addingTimeInterval(f.t) }
    /// ev = log2(N²/t) − log2(ISO/100) with N = 2, ISO 100: t = 4 / 2^ev.
    static func exposure(_ f: F) -> Exposure? { Exposure(time: 4 / pow(2, f.ev), fNumber: 2, iso: 100, bias: f.bias) }

    func find(_ frames: [F]) -> [Range<Int>] {
        BurstFinder().find(frames, date: Self.date, exposure: Self.exposure)
    }

    func testBurstAtOneExposure() {
        XCTAssertEqual(find((0..<4).map { F(t: Double($0) * 0.2, ev: 8, bias: 0) }), [0..<4])
    }

    func testSingleFrameIsNoBurst() {
        XCTAssertEqual(find([F(t: 0, ev: 8, bias: 0), F(t: 30, ev: 8, bias: 0)]), [])
    }

    func testStopsAtAnExposureChange() {
        let frames = [F(t: 0, ev: 6, bias: 0), F(t: 0.2, ev: 8, bias: 0), F(t: 0.4, ev: 8.2, bias: 0), F(t: 0.6, ev: 9, bias: 0)]
        XCTAssertEqual(find(frames), [1..<3])
    }

    func testBracketIsNoBurst() {
        XCTAssertEqual(find([F(t: 0, ev: 9, bias: -1), F(t: 0.2, ev: 8, bias: 0), F(t: 0.4, ev: 7, bias: 1)]), [])
    }

    func testStopsAtAGap() {
        XCTAssertEqual(find([F(t: 0, ev: 8, bias: 0), F(t: 0.3, ev: 8, bias: 0), F(t: 10, ev: 8, bias: 0)]), [0..<2])
    }
}

final class MergeGroupsTests: XCTestCase {
    typealias F = BurstFinderTests.F

    func find(_ frames: [F]) -> [Range<Int>] {
        MergeGroups().find(frames, date: BurstFinderTests.date, exposure: BurstFinderTests.exposure).groups
    }

    func bracket(at t: Double) -> [F] {
        [F(t: t, ev: 8, bias: 0), F(t: t + 0.2, ev: 9, bias: -1), F(t: t + 0.4, ev: 7, bias: 1)]
    }

    func testBracketAndBurstAreGroups() {
        let burst = (0..<3).map { F(t: 60 + Double($0) * 0.2, ev: 8, bias: 0) }
        XCTAssertEqual(find(bracket(at: 0) + burst), [0..<3, 3..<6])
    }

    /// Two brackets back to back: one group of six.
    func testBurstOfBracketsIsOneGroup() {
        XCTAssertEqual(find(bracket(at: 0) + bracket(at: 1)), [0..<6])
    }

    /// Three brackets back to back: whole brackets per group, at most six frames.
    func testLongRunKeepsBracketsWhole() {
        XCTAssertEqual(find(bracket(at: 0) + bracket(at: 1) + bracket(at: 2)), [0..<6, 6..<9])
    }

    /// A long burst splits evenly.
    func testLongBurstSplitsEvenly() {
        let burst = (0..<10).map { F(t: Double($0) * 0.125, ev: 8, bias: 0) }
        XCTAssertEqual(find(burst), [0..<5, 5..<10])
    }

    func testSeparateShotsAreNoGroup() {
        XCTAssertEqual(find([F(t: 0, ev: 8, bias: 0), F(t: 30, ev: 9, bias: 0)]), [])
    }
}

final class NoiseTuningTests: XCTestCase {
    private func start(_ iso: Double?) -> EditSettings.Noise { NoiseTuning.xT1.start(iso: iso)! }

    func testBaseISOIsAppleDefault() {
        XCTAssertEqual(start(200), NoiseTuning.appleDefault)
        XCTAssertEqual(start(nil), NoiseTuning.appleDefault)
    }

    func testRowsAreHitExactly() {
        XCTAssertEqual(start(3200).luminance, 0.45, accuracy: 1e-9)
        XCTAssertEqual(start(25600), start(6400))
    }

    /// Between rows, in stops: ISO 1100 is about halfway between 800 and 1600 on a log scale
    /// (log2(1100/800) ≈ 0.46).
    func testInterpolatesInStops() {
        let n = start(1131) // half a stop above 800
        XCTAssertEqual(n.luminance, 0.225, accuracy: 0.002)
    }

    func testMoreNoiseReductionAndLessSharpeningAsISORises() {
        var last = start(100)
        for iso in stride(from: 200.0, through: 12800, by: 100) {
            let n = start(iso)
            XCTAssertGreaterThanOrEqual(n.luminance, last.luminance)
            XCTAssertGreaterThanOrEqual(n.color, last.color)
            XCTAssertLessThanOrEqual(n.sharpness, last.sharpness)
            last = n
        }
    }

    func testEmptyTableKeepsCoreImageDefaults() {
        XCTAssertNil(NoiseTable([]).start(iso: 800))
    }
}
