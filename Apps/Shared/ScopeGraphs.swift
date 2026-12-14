import LightsmithKit
import SwiftUI

/// Cb to the right, Cr up. A thin hue ring at full saturation, square 75 % targets, the
/// skin-tone line, and the trace in the colours it measures.
struct Vectorscope: View {
    let trace: CGImage?
    let zoom: Double

    var body: some View {
        Canvas { ctx, size in
            let side = min(size.width, size.height)
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r = side / 2 - 4

            // Hue ring: one stroke, each angle in the hue that sits there.
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                       with: .conicGradient(Self.ring, center: c), lineWidth: 1)
            // Crosshair.
            var cross = Path()
            cross.move(to: CGPoint(x: c.x - r, y: c.y)); cross.addLine(to: CGPoint(x: c.x + r, y: c.y))
            cross.move(to: CGPoint(x: c.x, y: c.y - r)); cross.addLine(to: CGPoint(x: c.x, y: c.y + r))
            ctx.stroke(cross, with: .color(ScopeStyle.grid), lineWidth: 0.5)

            // Skin-tone line.
            let skin = Scopes.skinToneAngle * .pi / 180
            var line = Path()
            line.move(to: c)
            line.addLine(to: CGPoint(x: c.x + cos(skin) * r, y: c.y - sin(skin) * r))
            ctx.stroke(line, with: .color(.white.opacity(0.4)), lineWidth: 1)

            // Trace (already binned at this zoom).
            if let trace {
                var t = ctx
                t.blendMode = .plusLighter
                t.draw(Image(decorative: trace, scale: 1).interpolation(.medium),
                       in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            }

            // 75 % targets, where they fit.
            for target in Scopes.targets {
                let p = CGPoint(x: c.x + target.position.x * zoom * r, y: c.y - target.position.y * zoom * r)
                guard hypot(p.x - c.x, p.y - c.y) < r - 4 else { continue }
                ctx.stroke(Path(CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)),
                           with: .color(.white.opacity(0.5)), lineWidth: 1)
                let away = CGPoint(x: p.x + (p.x - c.x) / r * 11, y: p.y + (p.y - c.y) / r * 11)
                ctx.draw(Text(target.label).font(.system(size: 8, weight: .semibold)).foregroundStyle(.white.opacity(0.42)),
                         at: away)
            }
            if zoom != 1 {
                ctx.draw(Text("×\(Int(zoom))").font(.system(size: 9).monospacedDigit()).foregroundStyle(.white.opacity(0.6)),
                         at: CGPoint(x: size.width - 12, y: 9))
            }
        }
        .scopeTile()
    }

    /// The hue ring's colours, clockwise on screen from +Cb (the scope's angles run the other way).
    private static let ring: Gradient = {
        let steps = 72
        return Gradient(stops: (0...steps).map { i in
            let t = Double(i) / Double(steps)
            return .init(color: Color(hue: hue(atAngle: 2 * .pi * (1 - t)), saturation: 0.9, brightness: 0.9).opacity(0.7),
                         location: t)
        })
    }()

    /// Scope angle and hue of R, Yl, G, Cy, B, Mg: counter-clockwise order on the scope.
    private static let primaries: [(angle: Double, hue: Double)] = {
        let colours: [(Double, Double, Double)] = [(1, 0, 0), (1, 1, 0), (0, 1, 0), (0, 1, 1), (0, 0, 1), (1, 0, 1)]
        return colours.enumerated().map { i, c in
            let p = Scopes.vectorPosition(c.0, c.1, c.2)
            return (atan2(Double(p.y), Double(p.x)), Double(i) / 6)
        }
    }()

    /// Hue (0…1) of the saturated colour at a vectorscope angle (radians from +Cb, counter-
    /// clockwise), interpolated between the six primaries' positions.
    static func hue(atAngle a: Double) -> Double {
        let primaries = Self.primaries
        let angle = a.truncatingRemainder(dividingBy: 2 * .pi)
        for i in 0..<primaries.count {
            let p = primaries[i], q = primaries[(i + 1) % primaries.count]
            // Hue order R→Yl→G→Cy→B→Mg runs counter-clockwise on the scope.
            var start = p.angle, end = q.angle
            while end <= start { end += 2 * .pi }
            var x = angle
            while x < start { x += 2 * .pi }
            if x <= end {
                var hEnd = q.hue
                if hEnd < p.hue { hEnd += 1 }
                let h = p.hue + (x - start) / (end - start) * (hEnd - p.hue)
                return h.truncatingRemainder(dividingBy: 1)
            }
        }
        return 0
    }
}

/// Image columns left to right, luma 0–100 % bottom to top: solid lines at the ends, dotted
/// ones every 20 % and at 50 %, no numbers.
struct Waveform: View {
    let trace: CGImage?

    var body: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: 6, y: 6, width: size.width - 12, height: size.height - 12)
            for step in 0...10 where step % 2 == 0 || step == 5 {
                let edge = step == 0 || step == 10
                let y = plot.maxY - plot.height * Double(step) / 10
                var p = Path()
                p.move(to: CGPoint(x: plot.minX, y: y))
                p.addLine(to: CGPoint(x: plot.maxX, y: y))
                ctx.stroke(p, with: .color(edge ? .white.opacity(0.28) : ScopeStyle.grid),
                           style: StrokeStyle(lineWidth: 0.5, dash: edge ? [] : [1, 2]))
            }
            if let trace {
                var t = ctx
                t.blendMode = .plusLighter
                t.draw(Image(decorative: trace, scale: 1).interpolation(.medium), in: plot)
            }
        }
        .scopeTile()
    }
}

/// Luma as a soft grey hill with a crisp edge, red, green and blue as thin lines over it.
/// Scaled to the tallest hill short of the ends (`Scopes.Histogram.peak`: a narrow spike runs
/// off the top); clipped ends (pure black or white) are marked along the edges.
struct HistogramGraph: View, Equatable {
    let histogram: Scopes.Histogram?

    var body: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: 6, y: 6, width: size.width - 12, height: size.height - 10)
            // Quarter lines.
            for i in 1..<4 {
                let x = plot.minX + plot.width * CGFloat(i) / 4
                ctx.stroke(Path { $0.move(to: CGPoint(x: x, y: 0)); $0.addLine(to: CGPoint(x: x, y: size.height)) },
                           with: .color(ScopeStyle.grid), lineWidth: 1)
            }
            guard let h = histogram else { return }
            // The ends hold every clipped pixel: left out of the scale.
            let peak = h.peak
            guard peak > 0 else { return }
            func curve(_ bins: [UInt32], closed: Bool) -> Path {
                var p = Path()
                let n = bins.count
                for (i, count) in bins.enumerated() {
                    let x = plot.minX + plot.width * CGFloat(i) / CGFloat(n - 1)
                    let y = plot.minY + plot.height * (1 - min(1, CGFloat(count) / CGFloat(peak)))
                    if i == 0 { p.move(to: CGPoint(x: x, y: closed ? plot.maxY : y)) }
                    p.addLine(to: CGPoint(x: x, y: y))
                }
                if closed { p.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY)); p.closeSubpath() }
                return p
            }
            ctx.fill(curve(h.luma, closed: true),
                     with: .linearGradient(Gradient(colors: [.white.opacity(0.34), .white.opacity(0.06)]),
                                           startPoint: CGPoint(x: 0, y: plot.minY), endPoint: CGPoint(x: 0, y: plot.maxY)))
            ctx.stroke(curve(h.red, closed: false), with: .color(Color(red: 0.9, green: 0.22, blue: 0.22).opacity(0.75)), lineWidth: 1.2)
            ctx.stroke(curve(h.green, closed: false), with: .color(Color(red: 0.22, green: 0.84, blue: 0.31).opacity(0.75)), lineWidth: 1.2)
            ctx.stroke(curve(h.blue, closed: false), with: .color(Color(red: 0.25, green: 0.41, blue: 1).opacity(0.75)), lineWidth: 1.2)
            ctx.stroke(curve(h.luma, closed: false), with: .color(.white.opacity(0.95)), lineWidth: 1.4)
            // Clipping: a mark at each end, as bright as the share of pixels there.
            let total = Double(h.luma.reduce(0, +))
            if total > 0 {
                for (end, x) in [(h.luma[0], plot.minX), (h.luma[255], plot.maxX - 3)] where end > 0 {
                    let share = min(1, Double(end) / total * 20)
                    ctx.fill(Path(CGRect(x: x, y: plot.minY, width: 3, height: plot.height)),
                             with: .color(.white.opacity(0.25 + 0.75 * share)))
                }
            }
        }
        .scopeTile()
    }
}

/// The scopes' shared look: each graph on its own black tile with a hairline edge (the
/// graphs keep inside it), and faint guides.
enum ScopeStyle {
    static let grid = Color.white.opacity(0.08)
}

private extension View {
    func scopeTile() -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return background(Color(white: 0.04), in: shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
    }
}

/// The scopes' latest traces, watched only by the scopes (they change on every pan step). All
/// three at once: one change, not one each.
@MainActor
final class ScopeTraces: ObservableObject {
    @Published private(set) var current: (vector: CGImage?, waveform: CGImage?, histogram: Scopes.Histogram?) = (nil, nil, nil)

    func set(vector: CGImage?, waveform: CGImage?, histogram: Scopes.Histogram?) { current = (vector, waveform, histogram) }
    func clear() { if current.vector != nil || current.waveform != nil || current.histogram != nil { current = (nil, nil, nil) } }
}
