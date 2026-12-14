import CoreGraphics
import CoreImage
import Foundation

/// A drawn selection (docs/MASKS-PLAN.md M5 step 2): a linear or radial gradient, kept as its
/// parameters in the edit and drawn at each render's size. Points are normalized in the decoded
/// picture (top-left origin, before the crop, straighten and quarter turns), so a gradient stays
/// on what it was drawn over when the picture is cropped or turned. Lengths are shares of the
/// long edge, so a circle stays round.
public enum MaskGradient: Codable, Hashable, Sendable {
    case linear(GradientLine)
    case radial(GradientEllipse)

    /// Its kind, as a mask's behaviour (sliders, title, icon) goes by.
    public var region: MaskRegion {
        switch self {
        case .linear: return .linearGradient
        case .radial: return .radialGradient
        }
    }

    /// A new one in the middle of the picture: a linear one full at the top, gone by the middle
    /// (a graduated filter over the sky); a radial one round the centre, softly.
    public static func standard(_ region: MaskRegion) -> MaskGradient {
        region == .radialGradient
            ? .radial(GradientEllipse(center: CGPoint(x: 0.5, y: 0.5), radii: CGSize(width: 0.25, height: 0.18), angle: 0, feather: 0.5))
            : .linear(GradientLine(start: CGPoint(x: 0.5, y: 0.15), end: CGPoint(x: 0.5, y: 0.5)))
    }

    /// The gradient over `extent` (the decode's, which it's normalized in): 1 where it's full, 0
    /// where it's gone, eased in between (smoothstep), so it has no visible edge where it starts
    /// or ends.
    func image(in extent: CGRect) -> CIImage {
        let e = extent, long = max(e.width, e.height)
        guard e.width > 0, e.height > 0, !e.isInfinite else { return CIImage.empty() }
        func point(_ p: CGPoint) -> CGPoint { CGPoint(x: e.minX + p.x * e.width, y: e.maxY - p.y * e.height) }
        let ramp: CIImage
        switch self {
        case .linear(let line):
            let a = point(line.start), b = point(line.end)
            // At least a pixel apart: the same point has no direction.
            let d = max(hypot(b.x - a.x, b.y - a.y), 1), angle = atan2(b.y - a.y, b.x - a.x)
            let b1 = CGPoint(x: a.x + d * cos(angle), y: a.y + d * sin(angle))
            ramp = CIImage.empty().applyingFilter("CILinearGradient", parameters: [
                "inputPoint0": CIVector(cgPoint: a), "inputPoint1": CIVector(cgPoint: b1),
                "inputColor0": CIColor.white, "inputColor1": CIColor.black,
            ])
        case .radial(let ellipse):
            let rx = max(ellipse.radii.width * long, 1), ry = max(ellipse.radii.height * long, 1)
            // Full inside the inner ellipse, gone at the outer; Feather 0 still a pixel's softness.
            let inner = min(rx * (1 - min(max(ellipse.feather, 0), 1)), rx - 1)
            let circle = CIImage.empty().applyingFilter("CIRadialGradient", parameters: [
                kCIInputCenterKey: CIVector(x: 0, y: 0), "inputRadius0": max(inner, 0), "inputRadius1": rx,
                "inputColor0": CIColor.white, "inputColor1": CIColor.black,
            ])
            let c = point(ellipse.center)
            // `angle` turns clockwise on screen (y down); Core Image's y is up.
            ramp = circle.transformed(by: CGAffineTransform(translationX: c.x, y: c.y)
                .rotated(by: -ellipse.angle).scaledBy(x: 1, y: ry / rx))
        }
        // Smoothstep: 3x² − 2x³.
        return ramp.applyingFilter("CIColorPolynomial", parameters: [
            "inputRedCoefficients": CIVector(x: 0, y: 0, z: 3, w: -2),
            "inputGreenCoefficients": CIVector(x: 0, y: 0, z: 3, w: -2),
            "inputBlueCoefficients": CIVector(x: 0, y: 0, z: 3, w: -2),
            "inputAlphaCoefficients": CIVector(x: 1, y: 0, z: 0, w: 0),
        ]).cropped(to: e)
    }
}

/// A linear gradient: full at `start` and before it, gone at `end` and past it.
public struct GradientLine: Codable, Hashable, Sendable {
    public var start: CGPoint
    public var end: CGPoint

    public init(start: CGPoint, end: CGPoint) { (self.start, self.end) = (start, end) }
}

/// A radial gradient: an ellipse round `center`, its half-axes `radii` (shares of the long
/// edge; width along `angle`), turned by `angle` (radians, clockwise on screen). Full inside,
/// gone outside, fading over `feather` (0…1) of the way in from its edge.
public struct GradientEllipse: Codable, Hashable, Sendable {
    public var center: CGPoint
    public var radii: CGSize
    public var angle: Double
    public var feather: Double

    public init(center: CGPoint, radii: CGSize, angle: Double = 0, feather: Double = 0.5) {
        (self.center, self.radii, self.angle, self.feather) = (center, radii, angle, feather)
    }
}
