import LightsmithKit
import SwiftUI

/// Drawing on the decode over the picture on screen (the gradients' handles, the brush, an
/// object's clicks and strokes): points mapped through the crop, straighten and turns
/// (`EditRenderer.shownPoint`, `decodedPoint`).
protocol DrawnOverPicture {
    var settings: EditSettings { get }
    /// The decoded picture's size, pixels.
    var size: CGSize { get }
    /// The picture's size on screen, points.
    var shown: CGSize { get }
}

extension DrawnOverPicture {
    var long: CGFloat { max(size.width, size.height) }

    /// A decode point (normalized) on screen, and back.
    func onScreen(_ p: CGPoint) -> CGPoint {
        let n = EditRenderer.shownPoint(p, settings: settings, size: size, cropShown: true)
        return CGPoint(x: n.x * shown.width, y: n.y * shown.height)
    }
    func inDecode(_ p: CGPoint) -> CGPoint {
        EditRenderer.decodedPoint(CGPoint(x: p.x / shown.width, y: p.y / shown.height), settings: settings, size: size, cropShown: true)
    }
    /// Normalized decode point ↔ decode pixels (y down).
    func pixels(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: p.y * size.height) }
    func normalized(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / size.width, y: p.y / size.height) }
}

/// A gradient's handles over the picture (docs/MASKS-PLAN.md M5 step 2; both editors). Linear: a
/// line where it's full and one where it's gone, a handle on each, and one between them that
/// moves both. Radial: its ellipse (and, dashed, where its feather starts), a handle in the middle
/// that moves it, one on its long axis that sizes and turns it, and one on its short axis that
/// sizes that. Kept in the decode's coordinates (`MaskGradient`), drawn through the crop,
/// straighten and turns (`EditRenderer.shownPoint`). `dragging` says when a drag starts and ends
/// (one undo step, and quick renders, per drag).
struct GradientHandles: View, DrawnOverPicture {
    let gradient: MaskGradient
    let settings: EditSettings
    /// The decoded picture's size, pixels.
    let size: CGSize
    /// The picture's size on screen, points.
    let shown: CGSize
    let change: (MaskGradient) -> Void
    /// A drag began (its id) or ended (nil).
    let dragging: (UUID?) -> Void
    @State private var control = UUID()
    /// The gradient as the drag started, and where (decode pixels), for a move.
    @State private var start: (MaskGradient, CGPoint)?

    #if os(iOS)
    /// Finger-sized: drawn larger, and a 44-point target.
    private static let dot: CGFloat = 16, bigDot: CGFloat = 20, target: CGFloat = 44
    #else
    private static let dot: CGFloat = 10, bigDot: CGFloat = 12, target: CGFloat = 22
    #endif

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch gradient {
            case .linear(let line): linear(line)
            case .radial(let ellipse): radial(ellipse)
            }
        }
        .frame(width: shown.width, height: shown.height, alignment: .topLeading)
        .coordinateSpace(.named("gradient"))
        // Taken away mid-drag (another tool, Before, the selection undone): the drag never ends.
        .onDisappear { if start != nil { dragging(nil) } }
    }

    // MARK: Linear

    @ViewBuilder private func linear(_ line: GradientLine) -> some View {
        let a = onScreen(line.start), b = onScreen(line.end)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let d = CGVector(dx: b.x - a.x, dy: b.y - a.y), len = max(hypot(d.dx, d.dy), 0.001)
        // Across the gradient, long enough to cross the picture.
        let across = CGVector(dx: -d.dy / len * 4000, dy: d.dx / len * 4000)
        Path { p in
            for c in [a, b] {
                p.move(to: CGPoint(x: c.x - across.dx, y: c.y - across.dy))
                p.addLine(to: CGPoint(x: c.x + across.dx, y: c.y + across.dy))
            }
        }
        .stroke(.white.opacity(0.9), lineWidth: 1.5)
        .shadow(color: .black.opacity(0.6), radius: 1.5)
        .clipped()
        .allowsHitTesting(false)
        Path { p in p.move(to: a); p.addLine(to: b) }
            .stroke(.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            .allowsHitTesting(false)
        handle(at: a, help: "Where it's full", moving(\.start, of: line))
        handle(at: b, help: "Where it's gone", moving(\.end, of: line))
        handle(at: mid, big: true, help: "Move it") { g in moved(by: g) }
    }

    // MARK: Radial

    @ViewBuilder private func radial(_ e: GradientEllipse) -> some View {
        let c = pixels(e.center)
        let along = CGVector(dx: cos(e.angle), dy: sin(e.angle)), across = CGVector(dx: -sin(e.angle), dy: cos(e.angle))
        let rx = e.radii.width * long, ry = e.radii.height * long
        let cs = onScreen(e.center)
        let xs = onScreen(normalized(CGPoint(x: c.x + along.dx * rx, y: c.y + along.dy * rx)))
        let ys = onScreen(normalized(CGPoint(x: c.x + across.dx * ry, y: c.y + across.dy * ry)))
        let sx = hypot(xs.x - cs.x, xs.y - cs.y), sy = hypot(ys.x - cs.x, ys.y - cs.y)
        let turn = Angle(radians: atan2(xs.y - cs.y, xs.x - cs.x))
        let inner = 1 - min(max(e.feather, 0), 1)
        Ellipse()
            .stroke(.white.opacity(0.9), lineWidth: 1.5)
            .shadow(color: .black.opacity(0.6), radius: 1.5)
            .frame(width: 2 * sx, height: 2 * sy)
            .rotationEffect(turn)
            .position(cs)
            .allowsHitTesting(false)
        if inner > 0.02 {
            Ellipse()
                .stroke(.white.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .frame(width: 2 * sx * inner, height: 2 * sy * inner)
                .rotationEffect(turn)
                .position(cs)
                .allowsHitTesting(false)
        }
        handle(at: cs, big: true, help: "Move it") { g in moved(by: g) }
        handle(at: xs, help: "Size and turn it") { g in
            let v = offset(g, from: c)
            var out = e
            out.radii.width = max(hypot(v.dx, v.dy) / long, 0.005)
            out.angle = atan2(v.dy, v.dx)
            return .radial(out)
        }
        handle(at: ys, help: "Size it across") { g in
            let v = offset(g, from: c)
            var out = e
            // Along the short axis only, so it doesn't turn.
            out.radii.height = max(abs(v.dx * across.dx + v.dy * across.dy) / long, 0.005)
            return .radial(out)
        }
    }

    // MARK: Dragging

    /// A linear gradient's end (`key`) moved to the pointer.
    private func moving(_ key: WritableKeyPath<GradientLine, CGPoint>, of line: GradientLine) -> (DragGesture.Value) -> MaskGradient {
        { g in
            var l = line
            l[keyPath: key] = inDecode(g.location)
            return .linear(l)
        }
    }

    /// From `center` (decode pixels) to the pointer, in decode pixels.
    private func offset(_ g: DragGesture.Value, from center: CGPoint) -> CGVector {
        let p = pixels(inDecode(g.location))
        return CGVector(dx: p.x - center.x, dy: p.y - center.y)
    }

    /// The gradient as it started, moved by the drag (in the decode, so it follows the picture).
    private func moved(by g: DragGesture.Value) -> MaskGradient {
        let (first, from) = start ?? (gradient, pixels(inDecode(g.startLocation)))
        let to = pixels(inDecode(g.location))
        let dx = (to.x - from.x) / size.width, dy = (to.y - from.y) / size.height
        func shift(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
        switch first {
        case .linear(var l):
            (l.start, l.end) = (shift(l.start), shift(l.end))
            return .linear(l)
        case .radial(var e):
            e.center = shift(e.center)
            return .radial(e)
        }
    }

    private func handle(at p: CGPoint, big: Bool = false, help: String, _ update: @escaping (DragGesture.Value) -> MaskGradient) -> some View {
        let dot = big ? Self.bigDot : Self.dot
        return Circle()
            .fill(big ? Color.accentColor : .white)
            .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
            .frame(width: dot, height: dot)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .frame(width: Self.target, height: Self.target)
            .contentShape(Circle())
            .position(p)
            .accessibilityLabel(help)
            #if os(macOS)
            .help(help)
            .pointerStyle(.grabIdle)
            #endif
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("gradient"))
                .onChanged { g in
                    if start == nil {
                        start = (gradient, pixels(inDecode(g.startLocation)))
                        dragging(control)
                    }
                    change(update(g))
                }
                .onEnded { _ in
                    start = nil
                    dragging(nil)
                })
    }
}
