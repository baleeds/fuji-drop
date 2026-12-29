@testable import LightsmithKit
import simd
import XCTest

/// Per-tile alignment on synthetic frames: a textured scene where one region (a "subject")
/// moved by a sub-pixel amount between frames that otherwise line up.
final class TileAlignmentTests: XCTestCase {
    let w = 384, h = 256
    /// The subject: this rectangle of the reference.
    let subject = (x: 128, y: 80, width: 128, height: 112)

    /// Smooth random texture: a lattice of random levels every 5 px, blended with smoothstep.
    struct Texture {
        let lattice: [Float]
        let lw: Int
        init(width: Int, height: Int, seed: UInt64) {
            var g = SplitMix(seed)
            lw = width / 5 + 4
            lattice = (0..<(lw * (height / 5 + 4))).map { _ in g.unit() }
        }
        func value(_ x: Float, _ y: Float) -> Float {
            let gx = x / 5 + 1, gy = y / 5 + 1
            let x0 = Int(gx), y0 = Int(gy)
            func s(_ t: Float) -> Float { t * t * (3 - 2 * t) }
            let fx = s(gx - Float(x0)), fy = s(gy - Float(y0))
            let i = y0 * lw + x0
            let top = lattice[i] * (1 - fx) + lattice[i + 1] * fx
            let bottom = lattice[i + lw] * (1 - fx) + lattice[i + lw + 1] * fx
            return 0.05 + 0.4 * (top * (1 - fy) + bottom * fy)
        }
    }

    struct SplitMix {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
        /// About normal (sum of four uniforms), unit spread.
        mutating func normal() -> Float { (unit() + unit() + unit() + unit() - 2) * Float(3).squareRoot() }
    }

    /// The scene with the subject's content moved by `move` (right, down), plus noise.
    func frame(_ texture: Texture, move: SIMD2<Float>, noise: Float, seed: UInt64) -> XTransImage {
        var g = SplitMix(seed)
        var px = [UInt16](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                // Where this pixel's content came from in the reference.
                var sx = Float(x), sy = Float(y)
                let inside = sx - move.x >= Float(subject.x) && sx - move.x < Float(subject.x + subject.width)
                    && sy - move.y >= Float(subject.y) && sy - move.y < Float(subject.y + subject.height)
                if inside { sx -= move.x; sy -= move.y }
                let v = texture.value(sx, sy) + noise * g.normal()
                for c in 0..<3 { px[(y * w + x) * 3 + c] = UInt16(min(max(v * 65535, 0), 65535).rounded()) }
            }
        }
        return XTransImage(width: w, height: h, pixels: px, wb: [1, 1, 1], camXYZ: [Float](repeating: 0.3, count: 9),
                           make: "FUJIFILM", model: "X-T1", exposure: nil)
    }

    func flow(move: SIMD2<Float>, noise: Float) -> FlowGrid {
        let texture = Texture(width: w, height: h, seed: 7)
        let reference = frame(texture, move: .zero, noise: noise, seed: 1)
        let moved = frame(texture, move: move, noise: noise, seed: 2)
        let refPyramid = TileAlignment.pyramid(reference, limit: 65535)
        let pyramid = TileAlignment.pyramid(moved, homography: matrix_identity_float3x3, gain: 1, limit: 65535)
        return TileAlignment.flow(reference: refPyramid, frame: pyramid, noise: TileAlignment.noise(refPyramid.levels[0]))
    }

    /// A subject that moved 3.4 px right and 2.6 up is found to a fifth of a pixel; the still
    /// background keeps no shift.
    func testFindsASubPixelSubjectMove() {
        for noise: Float in [0, 0.01] {
            let f = flow(move: SIMD2(3.4, -2.6), noise: noise)
            let centre = f.value(Float(subject.x + subject.width / 2), Float(subject.y + subject.height / 2))
            XCTAssertEqual(centre.x, 3.4, accuracy: 0.2, "noise \(noise)")
            XCTAssertEqual(centre.y, -2.6, accuracy: 0.2, "noise \(noise)")
            for (x, y) in [(40, 40), (340, 40), (40, 220), (340, 220)] {
                XCTAssertLessThan(simd_length(f.value(Float(x), Float(y))), 0.2, "background at \(x), \(y), noise \(noise)")
            }
        }
    }

    /// A move beyond the finer levels' reach (11 px) is caught at quarter size.
    func testFindsALargerMove() {
        let f = flow(move: SIMD2(-11, 7.5), noise: 0.005)
        let centre = f.value(Float(subject.x + subject.width / 2), Float(subject.y + subject.height / 2))
        XCTAssertEqual(centre.x, -11, accuracy: 0.25)
        XCTAssertEqual(centre.y, 7.5, accuracy: 0.25)
    }

    /// Flat frames have nothing to match: no shift anywhere.
    func testFlatFramesStayPut() {
        let flat = [UInt16](repeating: 20000, count: w * h * 3)
        let image = XTransImage(width: w, height: h, pixels: flat, wb: [1, 1, 1], camXYZ: [Float](repeating: 0.3, count: 9),
                                make: "FUJIFILM", model: "X-T1", exposure: nil)
        let a = TileAlignment.pyramid(image, limit: 65535)
        let b = TileAlignment.pyramid(image, homography: matrix_identity_float3x3, gain: 1, limit: 65535)
        let f = TileAlignment.flow(reference: a, frame: b, noise: TileAlignment.noise(a.levels[0]))
        XCTAssertTrue(f.d.allSatisfy { $0 == .zero })
    }

    /// The warp reads the frame through the field: the subject's pixels come from where it moved.
    func testWarpFollowsTheField() {
        var grid = FlowGrid(spacing: 16, width: w, height: h)
        for i in grid.d.indices { grid.d[i] = SIMD2(2, -1) }
        let warp = FrameWarp(homography: simd_float3x3(rows: [SIMD3(1, 0, 0.5), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]), flow: grid)
        let p = warp.map(100, 50)
        XCTAssertEqual(p.x, 102.5, accuracy: 1e-4)
        XCTAssertEqual(p.y, 49, accuracy: 1e-4)
    }
}
