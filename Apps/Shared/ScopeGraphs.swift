import LightsmithKit
import SwiftUI

/// Cb to the right, Cr up. A thin hue ring at full saturation, square 75 % targets, the
/// skin-tone line, and the trace in the colours it measures.
struct Vectorscope: View {
    /// One pixel's place on the scope (`Scopes.vectorPosition`, before zoom) and its colour;
    /// its Rec.709 luma (0…1), for the histogram and waveform; and its column across the area the
    /// scopes measure (0…1; nil outside it), for the waveform.
    struct Probe: Equatable {
        let position: CGPoint
        let color: Color
        var luma: Double = 0
        var column: Double?
    }

    let trace: CGImage?
    let zoom: Double

    /// The scope's centre and radius in a canvas of `size`.
    static func plot(in size: CGSize) -> (center: CGPoint, radius: CGFloat) {
        (CGPoint(x: size.width / 2, y: size.height / 2), min(size.width, size.height) / 2 - 4)
    }

    var body: some View {
        Canvas { ctx, size in
            let (c, r) = Self.plot(in: size)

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

/// A ring where one pixel lands on a `Vectorscope` of the same size and zoom (laid over it, so
/// the scope itself isn't redrawn as it moves), filled with the pixel's colour. Past the rim at
/// 2×: pinned to it, dashed.
struct VectorscopeProbeMark: View {
    let probe: Vectorscope.Probe
    let zoom: Double

    var body: some View {
        Canvas { ctx, size in
            let (c, r) = Vectorscope.plot(in: size)
            let v = CGPoint(x: probe.position.x * zoom * r, y: -probe.position.y * zoom * r)
            let d = hypot(v.x, v.y), out = d > r, k = out ? r / d : 1
            let p = CGPoint(x: c.x + v.x * k, y: c.y + v.y * k)
            let ring = Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
            ctx.fill(ring, with: .color(probe.color))
            ctx.stroke(ring, with: .color(.black.opacity(0.8)), lineWidth: 3)
            ctx.stroke(ring, with: .color(.white), style: StrokeStyle(lineWidth: 1.5, dash: out ? [2, 2] : []))
        }
        .allowsHitTesting(false)
    }
}

/// The pointer's pixel over a `Waveform` (its column, and a dot at its luma) or a
/// `HistogramGraph` (a line at its luma), laid over the graph so only the mark redraws.
struct ScopeProbeLine: View {
    enum Graph { case waveform, histogram }
    let probe: Vectorscope.Probe
    let graph: Graph

    var body: some View {
        Canvas { ctx, size in
            let plot = graph == .waveform ? Waveform.plot(in: size) : HistogramGraph.plot(in: size)
            let column = graph == .waveform ? probe.column : probe.luma
            guard let column else { return }
            let x = plot.minX + plot.width * min(max(column, 0), 1)
            let line = Path { $0.move(to: CGPoint(x: x, y: plot.minY)); $0.addLine(to: CGPoint(x: x, y: plot.maxY)) }
            ctx.stroke(line, with: .color(.black.opacity(0.35)), lineWidth: 2)
            ctx.stroke(line, with: .color(.white.opacity(0.45)), lineWidth: 0.75)
            if graph == .waveform {
                let y = plot.maxY - plot.height * min(max(probe.luma, 0), 1)
                let dot = Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8))
                ctx.fill(dot, with: .color(probe.color))
                ctx.stroke(dot, with: .color(.black.opacity(0.8)), lineWidth: 2.5)
                ctx.stroke(dot, with: .color(.white), lineWidth: 1.2)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Image columns left to right, luma 0–100 % bottom to top, filling the tile's height (its edges
/// are 0 and 100 %): dotted lines every 20 % and at 50 %, no numbers.
struct Waveform: View {
    let trace: CGImage?

    static func plot(in size: CGSize) -> CGRect { CGRect(x: 6, y: 0, width: size.width - 12, height: size.height) }

    var body: some View {
        Canvas { ctx, size in
            let plot = Self.plot(in: size)
            for step in 1..<10 where step % 2 == 0 || step == 5 {
                let y = plot.maxY - plot.height * Double(step) / 10
                var p = Path()
                p.move(to: CGPoint(x: plot.minX, y: y))
                p.addLine(to: CGPoint(x: plot.maxX, y: y))
                ctx.stroke(p, with: .color(ScopeStyle.grid), style: StrokeStyle(lineWidth: 0.5, dash: [1, 2]))
            }
            if let trace {
                var t = ctx
                t.blendMode = .plusLighter
                t.draw(Image(decorative: trace, scale: 1).interpolation(.medium), in: plot)
            }
        }
        // The trace reaches the tile's top and bottom: kept inside its corners.
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .scopeTile()
    }
}

/// Drawn as the app's mark: red, green and blue as smooth ridges, each a bright line over a band
/// fading down (lightening where they overlap), over a faint luma hill; no grid. Where more than a
/// trace of pixels clip to black or white, a dot in that bottom corner (brighter as more do). Each point averages seven
/// bins; scaled to the tallest of those, the ends left out.
struct HistogramGraph: View, Equatable {
    let histogram: Scopes.Histogram?

    static func plot(in size: CGSize) -> CGRect { CGRect(x: 10, y: 8, width: size.width - 20, height: size.height - 14) }

    /// The mark's colours (tools/icon/icon.py, night): lines, then their bands' tops.
    private static let channels: [(line: Color, band: Color)] = [
        (Color(red: 0.31, green: 0.53, blue: 1), Color(red: 0.2, green: 0.21, blue: 0.65)),
        (Color(red: 0.36, green: 0.92, blue: 0.6), Color(red: 0.09, green: 0.53, blue: 0.56)),
        (Color(red: 1, green: 0.4, blue: 0.5), Color(red: 0.69, green: 0.38, blue: 0.5)),
    ]

    var body: some View {
        Canvas { ctx, size in
            let plot = Self.plot(in: size)
            guard let h = histogram else { return }
            let points = 64
            // Each point the mean of the bins round it, the ends (every clipped pixel) left out.
            func means(_ bins: [UInt32]) -> [Double] {
                let n = bins.count
                return (0...points).map { i in
                    let centre = Int((Double(i) / Double(points) * Double(n - 1)).rounded())
                    let lo = max(1, centre - 3), hi = min(n - 2, centre + 3)
                    return Double(bins[lo...hi].reduce(0) { $0 + UInt64($1) }) / Double(hi - lo + 1)
                }
            }
            let all = [h.luma, h.blue, h.green, h.red].map(means)
            // Scaled to the tallest hill.
            let peak = all.joined().max() ?? 0
            guard peak > 0 else { return }
            func ridge(_ m: [Double]) -> [CGPoint] {
                m.enumerated().map { i, v in
                    CGPoint(x: plot.minX + plot.width * CGFloat(i) / CGFloat(points),
                            y: plot.maxY + 1.5 - (plot.height + 1.5) * CGFloat(v / peak))
                }
            }
            func line(_ pts: [CGPoint]) -> Path { Self.smooth(pts) }
            func band(_ pts: [CGPoint]) -> Path {
                var p = Self.smooth(pts)
                p.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
                p.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
                p.closeSubpath()
                return p
            }
            var graph = ctx
            graph.clip(to: Path(CGRect(x: plot.minX, y: 0, width: plot.width, height: plot.maxY)))
            let fade = { (top: Color) in
                GraphicsContext.Shading.linearGradient(Gradient(colors: [top, top.opacity(0)]),
                                                       startPoint: CGPoint(x: 0, y: plot.minY), endPoint: CGPoint(x: 0, y: plot.maxY))
            }
            graph.fill(band(ridge(all[0])), with: fade(.white.opacity(0.14)))
            var lit = graph
            lit.blendMode = .plusLighter
            for (m, colour) in zip(all.dropFirst(), Self.channels) {
                let pts = ridge(m)
                lit.fill(band(pts), with: fade(colour.band.opacity(0.55)))
                lit.stroke(line(pts), with: .color(colour.line.opacity(0.9)),
                           style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
            // Clipping: a dot in the bottom corner at that end once more than a trace clips (0.02 %),
            // brighter on a log scale to full at 1 % (`clipStrength`).
            let total = Double(h.luma.reduce(0) { $0 + UInt64($1) })
            if total > 0 {
                for (end, x) in [(h.luma[0], plot.minX - 4), (h.luma[255], plot.maxX + 4)] {
                    guard let strength = Self.clipStrength(Double(end) / total) else { continue }
                    let dot = CGRect(x: x - 2.5, y: plot.maxY - 2.5, width: 5, height: 5)
                    ctx.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.3 + 0.7 * strength)))
                }
            }
        }
        .scopeTile()
    }

    /// How strongly to show a share of pixels clipped at one end: nil up to a trace (0.02 %: a few
    /// stray pixels, sharpening's), then 0…1 on a log scale, 1 from 1 %.
    static func clipStrength(_ share: Double) -> Double? {
        let trace = 0.0002, full = 0.01
        guard share > trace else { return nil }
        return min(1, log(share / trace) / log(full / trace))
    }

    /// A Catmull-Rom curve through `pts`, as cubic Béziers (the mark's ridges, icon.py `smooth`).
    private static func smooth(_ pts: [CGPoint]) -> Path {
        var p = Path()
        guard let first = pts.first else { return p }
        p.move(to: first)
        for i in 0..<(pts.count - 1) {
            let p0 = pts[max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(i + 2, pts.count - 1)]
            p.addCurve(to: p2,
                       control1: CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                       control2: CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6))
        }
        return p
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
