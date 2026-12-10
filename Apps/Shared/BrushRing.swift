import FujiDropKit
import SwiftUI

/// The brush on the picture (both editors): its edge, where it's half strength and, dashed, where
/// its feather starts and ends (`MaskBrush.fade`).
struct BrushRing: View {
    let center: CGPoint
    /// Points on screen.
    let radius: CGFloat
    /// 0…1: how wide its edge fades, centred on the radius.
    let feather: Double

    var body: some View {
        let (inner, outer) = MaskBrush.fade(radius: radius, feather: feather)
        ZStack {
            Circle()
                .stroke(.white.opacity(0.9), lineWidth: 1.5)
                .shadow(color: .black.opacity(0.6), radius: 1.5)
                .frame(width: 2 * radius, height: 2 * radius)
                .position(center)
            // Inner and outer are as far from the radius as each other: both, or neither.
            ForEach(outer - radius > 2 ? [inner, outer].filter { $0 > 2 } : [], id: \.self) { r in
                Circle()
                    .stroke(.white.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .frame(width: 2 * r, height: 2 * r)
                    .position(center)
            }
        }
        .allowsHitTesting(false)
    }
}

extension DrawnOverPicture {
    /// A brush of `size` (a share of the decode's long edge) on screen at `p`, through the crop's
    /// scale.
    func brushRadius(_ size: Double, at p: CGPoint) -> CGFloat {
        let d = inDecode(p)
        let a = onScreen(d), b = onScreen(CGPoint(x: d.x + size * long / self.size.width, y: d.y))
        return hypot(b.x - a.x, b.y - a.y)
    }
}
