import CoreGraphics
import CoreImage
import Foundation
import simd

/// Straighten, Vertical and Horizontal as one warp: the picture as the camera would have taken it
/// turned by those angles about its lens (docs/AUTO-PLAN.md, Straightening), its centre kept at the
/// frame's, scaled about it just enough to fill the frame, so there are no empty corners.
///
/// The camera's turn is undone in order: the roll (`straighten`), then the tip (`vertical`) along
/// the straightened picture's up, then the turn (`horizontal`). In pixels that's
/// `K · Ry(horizontal) · Rx(−vertical) · Rz(straighten) · K⁻¹`, with `K` the lens (its focal
/// length in pixels, the frame's centre as its axis). With Vertical and Horizontal at 0 it's the
/// turn alone (`turn`), rendered as an affine transform as before them, so those edits render as
/// they did.
public struct Upright: Equatable, Sendable {
    /// Maps the decoded picture's pixels (Core Image's: y up) to the straightened picture's, in
    /// homogeneous coordinates.
    public let matrix: simd_double3x3

    /// The most Vertical or Horizontal there can be.
    public static let limit = 30.0
    /// How far in front of the lens every corner of the picture stays (its depth, in focal
    /// lengths, against 1 unturned): a wide lens turned far brings corners round to the side of
    /// the camera, and past it the picture folds. Vertical and Horizontal are eased back together
    /// until it holds.
    static let nearest = 0.25
    /// The focal length taken when the file doesn't say (35 mm-equivalent).
    public static let defaultFocal35 = 35.0
    /// Angles this small (degrees) are none.
    static let least = 0.001

    /// Nil when the edit doesn't turn the picture.
    public init?(extent: CGRect, settings s: EditSettings) {
        self.init(extent: extent, straighten: s.straighten, vertical: s.vertical, horizontal: s.horizontal,
                  focal35: s.focal35)
    }

    /// Nil when there's nothing to undo.
    init?(extent e: CGRect, straighten: Double, vertical: Double = 0, horizontal: Double = 0, focal35: Double = 0) {
        var v = min(max(vertical, -Self.limit), Self.limit), h = min(max(horizontal, -Self.limit), Self.limit)
        guard abs(v) > Self.least || abs(h) > Self.least else {
            guard abs(straighten) > Self.least else { return nil }
            let t = Self.turn(extent: e, degrees: straighten)
            matrix = simd_double3x3(rows: [SIMD3(t.a, t.c, t.tx), SIMD3(t.b, t.d, t.ty), SIMD3(0, 0, 1)])
            return
        }
        let f = Self.focalPixels(focal35, extent: e)
        let (cx, cy) = (Double(e.midX), Double(e.midY))
        let k = simd_double3x3(rows: [SIMD3(f, 0, cx), SIMD3(0, f, cy), SIMD3(0, 0, 1)])
        func rotation() -> simd_double3x3 {
            Self.rotation(h, axis: [0, 1, 0]) * Self.rotation(-v, axis: [1, 0, 0]) * Self.rotation(straighten, axis: [0, 0, 1])
        }
        let rays = [(e.minX, e.minY), (e.maxX, e.minY), (e.minX, e.maxY), (e.maxX, e.maxY)]
            .map { k.inverse * SIMD3(Double($0.0), Double($0.1), 1) }
        var r = rotation()
        for _ in 0..<100 where rays.contains(where: { (r * $0).z < Self.nearest }) {
            (v, h) = (v * 0.95, h * 0.95)
            r = rotation()
        }
        let turned = k * r * k.inverse
        // The picture's centre back to the frame's (a long lens tipped far moves it out of frame),
        // then scaled about it to fill.
        let centre = Self.apply(turned, CGPoint(x: cx, y: cy))
        let (dx, dy) = (cx - Double(centre.x), cy - Double(centre.y))
        let fill = Self.fill(simd_double3x3(rows: [SIMD3(1, 0, dx), SIMD3(0, 1, dy), SIMD3(0, 0, 1)]) * turned, extent: e)
        matrix = simd_double3x3(rows: [SIMD3(fill, 0, cx - fill * Double(centre.x)),
                                       SIMD3(0, fill, cy - fill * Double(centre.y)), SIMD3(0, 0, 1)]) * turned
    }

    /// The turn alone (no Vertical or Horizontal) as an affine transform; nil for a perspective one.
    public var affine: CGAffineTransform? {
        guard matrix[0, 2] == 0, matrix[1, 2] == 0, matrix[2, 2] == 1 else { return nil }
        return CGAffineTransform(a: matrix[0, 0], b: matrix[0, 1], c: matrix[1, 0], d: matrix[1, 1],
                                 tx: matrix[2, 0], ty: matrix[2, 1])
    }

    /// `image` warped, still covering its extent (the extent to crop it back to).
    public func apply(to image: CIImage) -> CIImage {
        if let affine { return image.transformed(by: affine) }
        let e = image.extent
        // Where the warp puts the picture's corners (Core Image fits a perspective transform to them).
        func corner(_ x: CGFloat, _ y: CGFloat) -> CIVector { CIVector(cgPoint: apply(CGPoint(x: x, y: y))) }
        return image.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": corner(e.minX, e.maxY), "inputTopRight": corner(e.maxX, e.maxY),
            "inputBottomRight": corner(e.maxX, e.minY), "inputBottomLeft": corner(e.minX, e.minY),
        ])
    }

    /// `p` (pixels, y up) where the warp puts it.
    public func apply(_ p: CGPoint) -> CGPoint { Self.apply(matrix, p) }

    /// The warp back: a pixel of the straightened picture to the decoded picture's.
    public func unapply(_ p: CGPoint) -> CGPoint { Self.apply(matrix.inverse, p) }

    /// The turn alone: rotation about the centre (positive turns the picture counter-clockwise),
    /// scaled up just enough to fill the frame.
    static func turn(extent e: CGRect, degrees: Double) -> CGAffineTransform {
        let a = degrees * .pi / 180
        let fill = abs(cos(a)) + abs(sin(a)) * max(e.width / e.height, e.height / e.width)
        return CGAffineTransform(translationX: e.midX, y: e.midY)
            .rotated(by: a).scaledBy(x: fill, y: fill).translatedBy(x: -e.midX, y: -e.midY)
    }

    /// The focal length in pixels: a 35 mm-equivalent is the one that sees the 36 × 24 mm frame's
    /// diagonal as this frame's.
    static func focalPixels(_ focal35: Double, extent e: CGRect) -> Double {
        (focal35 > 0 ? focal35 : defaultFocal35) * hypot(Double(e.width), Double(e.height)) / hypot(36, 24)
    }

    static func apply(_ m: simd_double3x3, _ p: CGPoint) -> CGPoint {
        let q = m * SIMD3(Double(p.x), Double(p.y), 1)
        return CGPoint(x: q.x / q.z, y: q.y / q.z)
    }

    /// A turn by `degrees` about `axis` (right-handed: about z, positive is counter-clockwise).
    static func rotation(_ degrees: Double, axis: SIMD3<Double>) -> simd_double3x3 {
        simd_double3x3(simd_quatd(angle: degrees * .pi / 180, axis: axis))
    }

    /// The least scale about the centre at which the warped picture covers the frame: each of the
    /// frame's corners, seen from the centre, is as far out as the warped picture's edge reaches
    /// that way. (A turn's warped picture is convex, so covering the corners covers the frame.)
    static func fill(_ warp: simd_double3x3, extent e: CGRect) -> Double {
        let corners = [CGPoint(x: e.minX, y: e.minY), CGPoint(x: e.maxX, y: e.minY),
                       CGPoint(x: e.maxX, y: e.maxY), CGPoint(x: e.minX, y: e.maxY)]
        let quad = corners.map { apply(warp, $0) }.map { SIMD2(Double($0.x), Double($0.y)) }
        let c = SIMD2(Double(e.midX), Double(e.midY))
        var fill = 0.0
        for corner in corners {
            let d = SIMD2(Double(corner.x), Double(corner.y)) - c
            // How far along d (in d's) the ray from the centre leaves the warped picture.
            var reach = Double.infinity
            for i in 0..<4 {
                let a = quad[i], b = quad[(i + 1) % 4], edge = b - a
                let denominator = d.x * edge.y - d.y * edge.x
                guard abs(denominator) > 1e-12 else { continue }
                let ac = a - c
                let t = (ac.x * edge.y - ac.y * edge.x) / denominator
                let u = (ac.x * d.y - ac.y * d.x) / denominator
                if t > 0, u >= -1e-9, u <= 1 + 1e-9 { reach = min(reach, t) }
            }
            if reach.isFinite { fill = max(fill, 1 / reach) }
        }
        return fill > 0 ? fill : 1
    }
}
