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

/// A slider row's bar (both editors' `EditSlider`): the track's colours (`SliderTrack`, never black
/// or white), a faint tick at the start value when that's inside, and a marker at the value.
/// `value` and `anchor` are 0…1 across it.
struct ScrubBar: View {
    let value: Double
    let anchor: Double
    let track: SliderTrack
    let lit: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = CGFloat(value) * w, a = CGFloat(anchor) * w
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Self.gradient(track))
                    .frame(height: 4)
                    .opacity(lit ? 1 : 0.7)
                if a > 0.5, a < w - 0.5 {
                    Rectangle().fill(Color.white.opacity(0.4)).frame(width: 1, height: 8).offset(x: a - 0.5)
                }
                RoundedRectangle(cornerRadius: 2, style: .continuous).fill(Color.white)
                    .frame(width: 4, height: 12)
                    .background(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Color.black.opacity(0.6)).padding(-1))
                    .shadow(color: .black.opacity(0.5), radius: 1, y: 1)
                    .offset(x: x - 2)
            }
            .frame(width: w, height: geo.size.height)
        }
    }

    /// Each track's gradient, made once (a drag redraws the bar at the pointer's rate).
    private static let gradients: [SliderTrack: LinearGradient] = Dictionary(uniqueKeysWithValues:
        SliderTrack.allCases.map { track in
            (track, LinearGradient(colors: track.stops.map { Color(.sRGB, red: $0.x, green: $0.y, blue: $0.z) },
                                   startPoint: .leading, endPoint: .trailing))
        })

    private static func gradient(_ track: SliderTrack) -> LinearGradient { gradients[track]! }
}
