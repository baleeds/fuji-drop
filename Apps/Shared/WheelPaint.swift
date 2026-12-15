import LightsmithKit
import SwiftUI

/// The colour wheels' tints (`ColorGrading.Wheel`) laid out as the vectorscope (`WheelLayout`):
/// red at about 11 o'clock, yellow 9, green lower left, cyan lower right, blue 3, magenta upper
/// right. Both editors draw and read their wheels through it.
enum WheelPaint {
    /// How far a wheel's puck, handle or node moves for the pointer's travel: half, as the mouse is
    /// too quick for fine tints (it moves from where it's grabbed; a click doesn't jump it).
    static let dragSpeed: CGFloat = 0.5

    /// The rim's colours for an `AngularGradient` (which runs clockwise from the right).
    static let hues: [Color] = stride(from: 0.0, through: 360, by: 10).map { clockwise in
        let hue = WheelLayout.tintHue(scopeAngle: (360 - clockwise).truncatingRemainder(dividingBy: 360))
        return Color(hue: hue / 360, saturation: 0.75, brightness: 0.85)
    }

    /// A tint's place on the wheel, in its radii from the centre (y down).
    static func offset(_ w: ColorGrading.Wheel) -> CGPoint {
        let a = WheelLayout.scopeAngle(tintHue: w.hue) * .pi / 180
        return CGPoint(x: cos(a) * w.saturation, y: -sin(a) * w.saturation)
    }

    /// The tint hue at a place on the wheel (from the centre, y down).
    static func hue(at p: CGPoint) -> Double {
        var a = atan2(-p.y, p.x) * 180 / .pi
        if a < 0 { a += 360 }
        return WheelLayout.tintHue(scopeAngle: a)
    }
}
