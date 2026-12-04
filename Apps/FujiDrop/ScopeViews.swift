import FujiDropKit
import SwiftUI

/// Vectorscope and luma waveform side by side, styled after Scopes 2 (the owner's desktop tool).
struct ScopesPanel: View {
    @ObservedObject var model: EditorModel
    /// Watched on its own: the traces change for each step of a pan.
    @ObservedObject var traces: ScopeTraces

    var body: some View {
        HStack(spacing: 8) {
            Vectorscope(trace: traces.current.vector, zoom: model.scopeZoom)
                .aspectRatio(1, contentMode: .fit)
                .onTapGesture {
                    Haptics.selection()
                    model.scopeZoom = model.scopeZoom == 1 ? 2 : 1
                }
                .accessibilityLabel("Vectorscope")
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Switches between normal and 2× zoom")
            Waveform(trace: traces.current.waveform)
                .accessibilityLabel("Luma waveform")
        }
    }
}

/// Cb to the right, Cr up. Hue ring at full saturation, 75 % targets, skin-tone line.
struct Vectorscope: View {
    let trace: CGImage?
    let zoom: Double

    var body: some View {
        Canvas { ctx, size in
            let side = min(size.width, size.height)
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r = side / 2 - 3
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))

            // Hue ring: each segment coloured by the hue that sits at that angle.
            let segments = 90
            for i in 0..<segments {
                let a0 = Double(i) / Double(segments) * 2 * .pi, a1 = Double(i + 1) / Double(segments) * 2 * .pi
                var p = Path()
                p.addArc(center: c, radius: r, startAngle: .radians(-a0), endAngle: .radians(-a1), clockwise: true)
                ctx.stroke(p, with: .color(Color(hue: Self.hue(atAngle: (a0 + a1) / 2), saturation: 0.9, brightness: 0.9)),
                           lineWidth: 2)
            }
            // Crosshair.
            var cross = Path()
            cross.move(to: CGPoint(x: c.x - r, y: c.y)); cross.addLine(to: CGPoint(x: c.x + r, y: c.y))
            cross.move(to: CGPoint(x: c.x, y: c.y - r)); cross.addLine(to: CGPoint(x: c.x, y: c.y + r))
            ctx.stroke(cross, with: .color(.white.opacity(0.12)), lineWidth: 0.5)

            // Skin-tone line.
            let skin = Scopes.skinToneAngle * .pi / 180
            var line = Path()
            line.move(to: c)
            line.addLine(to: CGPoint(x: c.x + cos(skin) * r, y: c.y - sin(skin) * r))
            ctx.stroke(line, with: .color(.white.opacity(0.45)), lineWidth: 1)

            // Trace (already binned at this zoom).
            if let trace {
                var t = ctx
                t.blendMode = .plusLighter
                t.draw(Image(decorative: trace, scale: 1).interpolation(.medium),
                       in: CGRect(x: c.x - side / 2, y: c.y - side / 2, width: side, height: side))
            }

            // 75 % targets, where they fit.
            for target in Scopes.targets {
                let p = CGPoint(x: c.x + target.position.x * zoom * r, y: c.y - target.position.y * zoom * r)
                guard hypot(p.x - c.x, p.y - c.y) < r - 4 else { continue }
                ctx.stroke(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)),
                           with: .color(.white.opacity(0.55)), lineWidth: 1)
                let away = CGPoint(x: p.x + (p.x - c.x) / r * 12, y: p.y + (p.y - c.y) / r * 12)
                ctx.draw(Text(target.label).font(.system(size: 8)).foregroundStyle(.white.opacity(0.6)), at: away)
            }
            if zoom != 1 {
                ctx.draw(Text("×\(Int(zoom))").font(.system(size: 9).monospacedDigit()).foregroundStyle(.white.opacity(0.6)),
                         at: CGPoint(x: size.width - 12, y: 9))
            }
        }
    }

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

/// Image columns left to right, luma 0–100 % bottom to top.
struct Waveform: View {
    let trace: CGImage?

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
            let plot = CGRect(x: 26, y: 4, width: size.width - 30, height: size.height - 8)
            for step in 0...10 {
                let y = plot.maxY - plot.height * Double(step) / 10
                var p = Path()
                p.move(to: CGPoint(x: plot.minX, y: y))
                p.addLine(to: CGPoint(x: plot.maxX, y: y))
                ctx.stroke(p, with: .color(.white.opacity(step == 0 || step == 10 ? 0.3 : 0.12)),
                           style: StrokeStyle(lineWidth: 0.5, dash: step == 0 || step == 10 ? [] : [1, 2]))
                if step % 2 == 0 {
                    ctx.draw(Text("\(step * 10)").font(.system(size: 8).monospacedDigit()).foregroundStyle(.white.opacity(0.5)),
                             at: CGPoint(x: 12, y: y))
                }
            }
            if let trace {
                var t = ctx
                t.blendMode = .plusLighter
                t.draw(Image(decorative: trace, scale: 1).interpolation(.medium), in: plot)
            }
        }
    }
}
