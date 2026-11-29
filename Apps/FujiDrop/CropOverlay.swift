import FujiDropKit
import SwiftUI

/// The crop frame over the straightened picture: drag inside to move it, drag a corner to
/// resize (keeping `aspect`, normalized width / height, when set). Outside is dimmed, with
/// rule-of-thirds lines inside.
struct CropOverlay: View {
    @Binding var crop: EditSettings.Crop
    let aspect: Double?

    @State private var start: EditSettings.Crop?

    private enum Handle: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let r = rect(in: size)
            ZStack(alignment: .topLeading) {
                // Dim outside the crop.
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: size))
                    p.addRect(r)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                Path { p in
                    for i in 1...2 {
                        let x = r.minX + r.width * Double(i) / 3, y = r.minY + r.height * Double(i) / 3
                        p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                        p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                .allowsHitTesting(false)

                Rectangle()
                    .strokeBorder(Color.white, lineWidth: 1.5)
                    .frame(width: r.width, height: r.height)
                    .contentShape(Rectangle())
                    .offset(x: r.minX, y: r.minY)
                    .gesture(moveGesture(size: size))

                ForEach(Handle.allCases, id: \.self) { handle in
                    let p = point(handle, r)
                    Corner(handle: handle)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .position(p)
                        .gesture(resizeGesture(handle, size: size))
                }
            }
        }
    }

    private func rect(in size: CGSize) -> CGRect {
        let c = crop.clamped
        return CGRect(x: c.x * size.width, y: c.y * size.height, width: c.width * size.width, height: c.height * size.height)
    }

    private func point(_ h: Handle, _ r: CGRect) -> CGPoint {
        switch h {
        case .topLeft: return CGPoint(x: r.minX, y: r.minY)
        case .topRight: return CGPoint(x: r.maxX, y: r.minY)
        case .bottomLeft: return CGPoint(x: r.minX, y: r.maxY)
        case .bottomRight: return CGPoint(x: r.maxX, y: r.maxY)
        }
    }

    private func moveGesture(size: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { v in
                let s = start ?? crop.clamped
                if start == nil { start = s }
                var c = s
                c.x = s.x + v.translation.width / size.width
                c.y = s.y + v.translation.height / size.height
                crop = c.clamped
            }
            .onEnded { _ in start = nil }
    }

    private func resizeGesture(_ h: Handle, size: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { v in
                let s = start ?? crop.clamped
                if start == nil { start = s }
                let dx = v.translation.width / size.width, dy = v.translation.height / size.height
                // The opposite corner stays put.
                let left = h == .topLeft || h == .bottomLeft, top = h == .topLeft || h == .topRight
                let fixedX = left ? s.x + s.width : s.x, fixedY = top ? s.y + s.height : s.y
                let movingX = min(max((left ? s.x : s.x + s.width) + dx, 0), 1)
                let movingY = min(max((top ? s.y : s.y + s.height) + dy, 0), 1)
                var w = max(abs(fixedX - movingX), 0.05), hgt = max(abs(fixedY - movingY), 0.05)
                if let aspect {
                    // Follow whichever side moved further, then fit inside the picture.
                    if w / hgt > aspect { hgt = w / aspect } else { w = hgt * aspect }
                    let maxW = left ? fixedX : 1 - fixedX, maxH = top ? fixedY : 1 - fixedY
                    let k = min(1, maxW / w, maxH / hgt)
                    w *= k
                    hgt *= k
                }
                crop = EditSettings.Crop(x: left ? fixedX - w : fixedX, y: top ? fixedY - hgt : fixedY,
                                         width: w, height: hgt).clamped
            }
            .onEnded { _ in start = nil }
    }

    private struct Corner: View {
        let handle: Handle
        var body: some View {
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2), l: Double = 16
                let sx: Double = handle == .topLeft || handle == .bottomLeft ? 1 : -1
                let sy: Double = handle == .topLeft || handle == .topRight ? 1 : -1
                var p = Path()
                p.move(to: CGPoint(x: c.x + sx * l, y: c.y))
                p.addLine(to: c)
                p.addLine(to: CGPoint(x: c.x, y: c.y + sy * l))
                ctx.stroke(p, with: .color(.white), style: StrokeStyle(lineWidth: 4, lineCap: .square))
            }
        }
    }
}
