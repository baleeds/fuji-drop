import Combine
import CoreGraphics
import LightsmithKit
import SwiftUI
import simd

// The colour editor's pages (`ColorStudio`): Editor (Capture One's ranges, on an Oklab wheel with
// the photo's colours scattered over it), in the Color tool and the Refinery; Warp (Resolve's
// hue–saturation mesh) and Curves (Resolve's six), the Refinery's only. Each edits
// `MacEditorModel.studio`: the Refinery's draft stock while it's open, else the photo's.

// MARK: - The photo's colours

/// The picture as it reaches the colour editor (everything before it, `MacEditorModel
/// .refreshStudioProbe`), read into linear sRGB: its colours scattered on the wheels, the colour
/// under the pointer marked on them and on the curves, and what the dropper picks.
@MainActor
final class StudioProbe: ObservableObject {
    struct Dot { let a: Double, b: Double, color: Color }
    /// Oklab lightness, chroma, hue, a and b, and linear sRGB.
    struct Hovered: Equatable { let l: Double, c: Double, h: Double, a: Double, b: Double, linear: SIMD3<Double> }

    @Published private(set) var dots: [Dot] = []
    @Published private(set) var hovered: Hovered?
    /// The settings the picture was made with (the colour editor's cleared).
    private(set) var settings: EditSettings?
    private var pixels: [SIMD3<Float>] = []
    private var size = (width: 0, height: 0)
    private var point: CGPoint?
    private var watch: AnyCancellable?

    init(pointer: PixelProbe) {
        watch = pointer.$point.sink { [weak self] p in
            MainActor.assumeIsolated {
                self?.point = p
                self?.updateHovered()
            }
        }
    }

    func set(_ image: CGImage, settings: EditSettings) {
        self.settings = settings
        let k = min(1, 420 / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * k)), h = max(1, Int(Double(image.height) * k))
        var floats = [Float](repeating: 0, count: w * h * 4)
        let drawn: Bool = floats.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                                      space: EditRenderer.linearSRGB,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return }
        pixels = (0..<(w * h)).map { SIMD3(floats[$0 * 4], floats[$0 * 4 + 1], floats[$0 * 4 + 2]) }
        size = (w, h)
        // About 2,500 dots, evenly over the picture.
        let step = max(1, Int((Double(w * h) / 2500).squareRoot()))
        var out: [Dot] = []
        for y in stride(from: 0, to: h, by: step) {
            for x in stride(from: 0, to: w, by: step) {
                let c = pixels[y * w + x]
                let lin = SIMD3<Double>(Double(c.x), Double(c.y), Double(c.z))
                let lab = Oklab.fromLinear(lin)
                let e = simd_clamp(lin, .zero, SIMD3(repeating: 1))
                out.append(Dot(a: lab.y, b: lab.z,
                               color: Color(.sRGB, red: SRGB.encode(e.x), green: SRGB.encode(e.y), blue: SRGB.encode(e.z))))
            }
        }
        dots = out
        updateHovered()
    }

    /// The linear sRGB colour at `point` (normalized in the picture, top-left origin): a 3 × 3 mean.
    func color(at point: CGPoint) -> SIMD3<Double>? {
        guard size.width > 0, (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        // The bitmap's first row is the picture's top.
        let cx = min(size.width - 1, Int(point.x * CGFloat(size.width)))
        let cy = min(size.height - 1, Int(point.y * CGFloat(size.height)))
        var sum = SIMD3<Double>.zero, n = 0.0
        for y in max(0, cy - 1)...min(size.height - 1, cy + 1) {
            for x in max(0, cx - 1)...min(size.width - 1, cx + 1) {
                let c = pixels[y * size.width + x]
                sum += SIMD3(Double(c.x), Double(c.y), Double(c.z))
                n += 1
            }
        }
        return sum / n
    }

    private func updateHovered() {
        let next = point.flatMap { color(at: $0) }.map { lin -> Hovered in
            let p = Oklab.lch(linear: lin), lab = Oklab.fromLinear(lin)
            return Hovered(l: p.l, c: p.c, h: p.h, a: lab.y, b: lab.z, linear: lin)
        }
        if next != hovered { hovered = next }
    }
}

// MARK: - The wheel

/// The Oklab hue–chroma wheel the pages draw on: each hue at the angle the vectorscope shows it
/// (`WheelLayout`), chroma out to `ColorStudio.maxChroma` at the rim.
enum StudioWheel {
    static let lightness = 0.72

    /// The disc, drawn once.
    static let image: CGImage? = {
        let n = 220
        var px = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n {
                let u = (Double(x) + 0.5) / Double(n) * 2 - 1, v = 1 - (Double(y) + 0.5) / Double(n) * 2
                let r = hypot(u, v)
                guard r <= 1.01 else { continue }
                var a = atan2(v, u) * 180 / .pi
                if a < 0 { a += 360 }
                let h = WheelLayout.oklabHue(scopeAngle: a)
                let c = Oklab.displayColor(l: lightness, c: min(r, 1) * ColorStudio.maxChroma, h: h)
                let i = (y * n + x) * 4
                let alpha = min(max((1.01 - r) / 0.01, 0), 1)
                px[i] = UInt8(c.x * 255 * alpha)
                px[i + 1] = UInt8(c.y * 255 * alpha)
                px[i + 2] = UInt8(c.z * 255 * alpha)
                px[i + 3] = UInt8(alpha * 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4, space: SRGB.space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }()

    /// Where Oklab `a`, `b` sit in a wheel of `radius` (centred at `radius`, `radius`).
    static func point(a: Double, b: Double, radius r: CGFloat) -> CGPoint {
        var h = atan2(b, a) * 180 / .pi
        if h < 0 { h += 360 }
        return point(hue: h, chroma: hypot(a, b), radius: r)
    }

    static func point(hue: Double, chroma: Double, radius r: CGFloat) -> CGPoint {
        let a = WheelLayout.scopeAngle(oklabHue: hue) * .pi / 180, k = chroma / ColorStudio.maxChroma * r
        return CGPoint(x: r + cos(a) * k, y: r - sin(a) * k)
    }

    /// The Oklab a, b under a point of the wheel.
    static func ab(_ p: CGPoint, radius r: CGFloat) -> SIMD2<Double> {
        let (h, c) = hueChroma(p, radius: r)
        return SIMD2(c * cos(h * .pi / 180), c * sin(h * .pi / 180))
    }

    static func hueChroma(_ p: CGPoint, radius r: CGFloat) -> (hue: Double, chroma: Double) {
        var a = atan2(r - p.y, p.x - r) * 180 / .pi
        if a < 0 { a += 360 }
        return (WheelLayout.oklabHue(scopeAngle: a), hypot(p.x - r, p.y - r) / r * ColorStudio.maxChroma)
    }

    static func color(hue: Double, chroma: Double = 0.14, lightness l: Double = 0.7) -> Color {
        let c = Oklab.displayColor(l: l, c: chroma, h: hue)
        return Color(.sRGB, red: c.x, green: c.y, blue: c.z)
    }

    /// The wheel's disc, its rings and the photo's colours.
    @ViewBuilder static func background(dots: [StudioProbe.Dot], radius r: CGFloat, rings: Int = 4) -> some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                    .frame(width: r * 2, height: r * 2)
                    .opacity(0.55)
            }
            Circle().fill(Color.black.opacity(0.35)).frame(width: r * 2, height: r * 2)
            Canvas { ctx, _ in
                for i in 1...rings {
                    let k = CGFloat(i) / CGFloat(rings) * r
                    ctx.stroke(Path(ellipseIn: CGRect(x: r - k, y: r - k, width: 2 * k, height: 2 * k)),
                               with: .color(.white.opacity(i == rings ? 0.3 : 0.1)), lineWidth: 1)
                }
                for dot in dots {
                    let p = point(a: dot.a, b: dot.b, radius: r)
                    guard hypot(p.x - r, p.y - r) <= r * 1.02 else { continue }
                    ctx.fill(Path(CGRect(x: p.x - 1, y: p.y - 1, width: 2, height: 2)), with: .color(dot.color.opacity(0.85)))
                }
            }
            .frame(width: r * 2, height: r * 2)
        }
    }

    /// The pointer's colour on the wheel: a ring.
    @ViewBuilder static func hoverMark(_ hovered: StudioProbe.Hovered?, radius r: CGFloat) -> some View {
        if let hovered {
            Circle().strokeBorder(Color.white, lineWidth: 1.5)
                .background(Circle().strokeBorder(Color.black.opacity(0.6), lineWidth: 3))
                .frame(width: 12, height: 12)
                .position(point(a: hovered.a, b: hovered.b, radius: r))
                .allowsHitTesting(false)
        }
    }
}

/// A round handle dragged in a named space: reports where it's moved to (from where it was
/// grabbed, at `WheelPaint.dragSpeed`), and holds the model's dragging control (one undo step,
/// interactive renders).
private struct StudioHandle: View {
    let at: CGPoint
    var size: CGFloat = 11
    var fill: Color = .white
    var ring: Color = .black
    var square = false
    let space: String
    @ObservedObject var model: MacEditorModel
    let moved: (CGPoint) -> Void
    var ended: (() -> Void)?
    @State private var id = UUID()
    @State private var grabbed: CGPoint?

    var body: some View {
        Group {
            if square {
                RoundedRectangle(cornerRadius: 2).fill(fill).overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(ring, lineWidth: 1.5))
            } else {
                Circle().fill(fill).overlay(Circle().strokeBorder(ring, lineWidth: 1.5))
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle().inset(by: -4))
        .position(at)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
            .onChanged { g in
                if model.activeControl != id { model.setDragging(id) }
                let from = grabbed ?? at
                if grabbed == nil { grabbed = at }
                moved(CGPoint(x: from.x + g.translation.width * WheelPaint.dragSpeed,
                              y: from.y + g.translation.height * WheelPaint.dragSpeed))
            }
            .onEnded { _ in
                grabbed = nil
                model.setDragging(nil)
                ended?()
            })
    }
}

// MARK: - Editor (ranges)

/// Capture One's Color Editor: the photo's colours on the wheel with each range's slice over them
/// (drag the slice's handles: its middle turns it, the side widens its core, the outer edge its
/// falloff, the two on the spoke its chroma band); a chip per range, + to pick one from the
/// photo or start from a colour; then the selected range's adjustments, Uniformity and
/// selection.
struct StudioRangesPage: View {
    @ObservedObject var model: MacEditorModel
    @ObservedObject var probe: StudioProbe

    init(model: MacEditorModel) {
        self.model = model
        probe = model.studioProbe
    }

    private var ranges: [ColorRange] { model.studio.ranges }
    private var selected: ColorRange? { ranges.first { $0.id == model.selectedRange } }

    var body: some View {
        RangeWheel(model: model, probe: probe)
            .padding(.top, 6)
        rangeRow
        if let selected {
            RangeControls(model: model, id: selected.id)
        } else {
            Note(ranges.isEmpty
                 ? "Add a range: pick a colour in the photo with the dropper, or start from one of the colours. Each range has its own Hue, Saturation and Lightness, and Uniformity to even it out (foliage, sky)."
                 : "Select a range to adjust it.")
        }
    }

    private var rangeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Chip(title: model.pickingColor == .range ? "Click a colour" : "Pick", systemImage: "eyedropper",
                     selected: model.pickingColor == .range) {
                    model.pickingColor = model.pickingColor == .range ? nil : .range
                }
                .help("Then click a colour in the photo: a new range round it")
                Menu {
                    ForEach(ColorRange.Preset.allCases) { preset in
                        Button(preset.name) { model.addRange(preset.range) }
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                .disabled(ranges.count >= ColorStudio.maxRanges)
                Spacer()
                if let selected {
                    Button { model.showRange.toggle() } label: {
                        Image(systemName: model.showRange ? "eye.fill" : "eye")
                            .foregroundStyle(model.showRange ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(model.showRange ? "Show the photo" : "Show only \(selected.name)'s colours (the rest grey)")
                    Button { model.deleteRange(selected.id) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help("Delete \(selected.name)")
                }
            }
            if !ranges.isEmpty {
                FlowChips(ranges: ranges, selected: model.selectedRange) { model.selectedRange = $0 } menu: { id in
                    Button("Duplicate") { model.duplicateRange(id) }
                    Button(ranges.first { $0.id == id }?.isEnabled == false ? "Turn On" : "Turn Off") { toggle(id) }
                    Divider()
                    Button("Delete", role: .destructive) { model.deleteRange(id) }
                }
            }
        }
        .controlSize(.small)
    }

    private func toggle(_ id: UUID) {
        var studio = model.studio
        guard let i = studio.ranges.firstIndex(where: { $0.id == id }) else { return }
        studio.ranges[i].isEnabled.toggle()
        model.studio = studio
    }
}

/// The ranges as chips: a swatch of the picked colour, the name; dimmed when off, a dot when it
/// changes something.
private struct FlowChips<Menu: View>: View {
    let ranges: [ColorRange]
    let selected: UUID?
    let select: (UUID) -> Void
    @ViewBuilder let menu: (UUID) -> Menu

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(ranges) { r in
                Button { select(r.id) } label: {
                    HStack(spacing: 5) {
                        Circle().fill(StudioWheel.color(hue: r.hue, chroma: r.targetChroma, lightness: r.targetLightness))
                            .frame(width: 12, height: 12)
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.4), lineWidth: 0.5))
                        Text(r.name).lineLimit(1)
                        if !r.isNeutral { Circle().fill(Color.lightsmith).frame(width: 5, height: 5) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(r.isEnabled ? 1 : 0.45)
                }
                .buttonStyle(.bordered)
                .tint(selected == r.id ? Color.lightsmith : .gray)
                .contextMenu { menu(r.id) }
            }
        }
    }
}

/// The wheel with every range's slice; the selected one's handles.
private struct RangeWheel: View {
    @ObservedObject var model: MacEditorModel
    @ObservedObject var probe: StudioProbe
    private static let space = "rangeWheel"

    var body: some View {
        GeometryReader { geo in
            let r = min(geo.size.width, geo.size.height) / 2
            ZStack(alignment: .topLeading) {
                StudioWheel.background(dots: probe.dots, radius: r)
                Canvas { ctx, _ in
                    for range in model.studio.ranges {
                        draw(range, selected: range.id == model.selectedRange, in: &ctx, radius: r)
                    }
                }
                .frame(width: r * 2, height: r * 2)
                .allowsHitTesting(false)
                StudioWheel.hoverMark(probe.hovered, radius: r)
                if let id = model.selectedRange, let range = model.studio.ranges.first(where: { $0.id == id }) {
                    handles(range, radius: r)
                }
            }
            .frame(width: r * 2, height: r * 2)
            .coordinateSpace(name: Self.space)
            .contentShape(Circle())
            .onTapGesture { p in select(at: p, radius: r) }
            .frame(maxWidth: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: .infinity)
    }

    /// The slice: its core filled, its falloff as a fainter band either side.
    private func draw(_ range: ColorRange, selected: Bool, in ctx: inout GraphicsContext, radius r: CGFloat) {
        let lo = range.chromaLow, hi = min(range.chromaHigh, ColorStudio.maxChroma)
        let colour = Color.white.opacity(range.isEnabled ? 1 : 0.4)
        let outer = sector(from: range.hue - range.width - range.falloff, to: range.hue + range.width + range.falloff, lo, hi, r)
        let core = sector(from: range.hue - range.width, to: range.hue + range.width, lo, hi, r)
        ctx.fill(outer, with: .color(colour.opacity(selected ? 0.1 : 0.05)))
        ctx.stroke(outer, with: .color(colour.opacity(selected ? 0.6 : 0.3)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        ctx.fill(core, with: .color(colour.opacity(selected ? 0.18 : 0.08)))
        ctx.stroke(core, with: .color(colour.opacity(selected ? 1 : 0.5)), lineWidth: selected ? 1.5 : 1)
    }

    private func sector(from h0: Double, to h1: Double, _ c0: Double, _ c1: Double, _ r: CGFloat) -> Path {
        var p = Path()
        let steps = max(2, Int(abs(h1 - h0) / 3))
        for i in 0...steps {
            let h = h0 + (h1 - h0) * Double(i) / Double(steps)
            let pt = StudioWheel.point(hue: h, chroma: c1, radius: r)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        for i in (0...steps).reversed() {
            p.addLine(to: StudioWheel.point(hue: h0 + (h1 - h0) * Double(i) / Double(steps), chroma: c0, radius: r))
        }
        p.closeSubpath()
        return p
    }

    @ViewBuilder private func handles(_ range: ColorRange, radius r: CGFloat) -> some View {
        let mid = (range.chromaLow + min(range.chromaHigh, ColorStudio.maxChroma)) / 2
        let hi = min(range.chromaHigh, ColorStudio.maxChroma)
        // Middle: turns the slice.
        StudioHandle(at: StudioWheel.point(hue: range.hue, chroma: mid, radius: r), size: 13,
                     fill: StudioWheel.color(hue: range.hue, chroma: range.targetChroma, lightness: range.targetLightness),
                     ring: .white, space: Self.space, model: model) { p in
            update(range.id) { $0.hue = StudioWheel.hueChroma(p, radius: r).hue }
        }
        // The core's edge.
        StudioHandle(at: StudioWheel.point(hue: range.hue + range.width, chroma: mid, radius: r), size: 9,
                     space: Self.space, model: model) { p in
            let off = abs(ColorStudio.hueOffset(StudioWheel.hueChroma(p, radius: r).hue / 360, range.hue / 360) * 360)
            update(range.id) { $0.width = min(max(off, 0), 90) }
        }
        // The falloff's edge.
        StudioHandle(at: StudioWheel.point(hue: range.hue + range.width + range.falloff, chroma: mid, radius: r), size: 8,
                     fill: .clear, ring: .white, space: Self.space, model: model) { p in
            let off = abs(ColorStudio.hueOffset(StudioWheel.hueChroma(p, radius: r).hue / 360, range.hue / 360) * 360)
            update(range.id) { $0.falloff = min(max(off - $0.width, 2), 120) }
        }
        // The chroma band's ends, on the slice's spoke.
        StudioHandle(at: StudioWheel.point(hue: range.hue, chroma: range.chromaLow, radius: r), size: 8, square: true,
                     space: Self.space, model: model) { p in
            let c = StudioWheel.hueChroma(p, radius: r).chroma
            update(range.id) { $0.chromaLow = min(max(c, 0), $0.chromaHigh - 0.01) }
        }
        StudioHandle(at: StudioWheel.point(hue: range.hue, chroma: hi, radius: r), size: 8, square: true,
                     space: Self.space, model: model) { p in
            let c = StudioWheel.hueChroma(p, radius: r).chroma
            update(range.id) { $0.chromaHigh = min(max(c, $0.chromaLow + 0.01), ColorStudio.maxChroma) }
        }
    }

    private func update(_ id: UUID, _ change: (inout ColorRange) -> Void) {
        var studio = model.studio
        guard let i = studio.ranges.firstIndex(where: { $0.id == id }) else { return }
        change(&studio.ranges[i])
        model.studio = studio
    }

    /// A click on the wheel selects the range whose slice it's in (the narrowest first).
    private func select(at p: CGPoint, radius r: CGFloat) {
        let (h, c) = StudioWheel.hueChroma(p, radius: r)
        let hit = model.studio.ranges
            .filter { abs(ColorStudio.hueOffset(h / 360, $0.hue / 360) * 360) <= $0.width + $0.falloff && c >= $0.chromaLow - 0.01 && c <= $0.chromaHigh + 0.01 }
            .min { $0.width + $0.falloff < $1.width + $1.falloff }
        if let hit { model.selectedRange = hit.id }
    }
}

/// The selected range's sliders.
private struct RangeControls: View {
    @ObservedObject var model: MacEditorModel
    let id: UUID

    private var range: Binding<ColorRange> {
        Binding(get: { model.studio.ranges.first { $0.id == id } ?? ColorRange(name: "", hue: 0) },
                set: { v in
                    var studio = model.studio
                    guard let i = studio.ranges.firstIndex(where: { $0.id == id }) else { return }
                    studio.ranges[i] = v
                    model.studio = studio
                })
    }

    var body: some View {
        let r = range
        SectionHeader(r.wrappedValue.name)
        EditSlider("Hue", value: r.hueShift, model: model, display: { v in
            let d = Int((v * ColorRange.rangeHueDegrees).rounded())
            return d == 0 ? "0°" : String(format: "%+d°", d)
        })
        EditSlider("Saturation", value: r.saturation, model: model)
        EditSlider("Lightness", value: r.lightness, model: model)
        SectionHeader("Uniformity")
        // Skin is evened by the Skin mask's Uniformity, which knows where the people are and
        // keeps texture; the Skin range's own shows only when an edit already uses it, and in the
        // Refinery (a stock can't know where the people are).
        let v = r.wrappedValue
        if model.refinery == nil, v.name == ColorRange.Preset.skin.name
            && max(v.hueUniformity, v.saturationUniformity, v.lightnessUniformity) <= 0.001 {
            Note("To even skin, use Uniformity in the Skin mask: it evens each person's skin toward their own tone and keeps its texture.")
        } else {
            EditSlider("Hue", value: r.hueUniformity, range: SliderRange.unit, model: model)
            EditSlider("Saturation", value: r.saturationUniformity, range: SliderRange.unit, model: model)
            EditSlider("Lightness", value: r.lightnessUniformity, range: SliderRange.unit, model: model)
            Note("Uniformity pulls the range's colours toward the one it was picked from: patchy foliage or a blotchy sky made even.")
        }
        SectionHeader("Selection")
        EditSlider("Centre", value: r.hue, range: 0...360, defaultValue: r.wrappedValue.hue, model: model,
                   display: { "\(Int($0.rounded()) % 360)°" })
        EditSlider("Width", value: r.width, range: 0...90, defaultValue: 15, model: model, display: { "±\(Int($0.rounded()))°" })
        EditSlider("Falloff", value: r.falloff, range: 2...120, defaultValue: 25, model: model, display: { "\(Int($0.rounded()))°" })
        EditSlider("Saturation From", value: r.chromaLow, range: 0...0.3, model: model,
                   display: { $0 <= 1e-4 ? "Any" : "\(Int(($0 / ColorStudio.maxChroma * 100).rounded()))" })
        EditSlider("Saturation To", value: r.chromaHigh, range: 0.02...ColorStudio.maxChroma, defaultValue: ColorStudio.maxChroma,
                   model: model, display: { $0 >= ColorStudio.maxChroma - 1e-4 ? "Any" : "\(Int(($0 / ColorStudio.maxChroma * 100).rounded()))" })
        EditSlider("Lightness From", value: r.lightLow, range: SliderRange.unit, model: model,
                   display: { $0 <= 1e-4 ? "Any" : "\(Int(($0 * 100).rounded()))" })
        EditSlider("Lightness To", value: r.lightHigh, range: SliderRange.unit, defaultValue: 1, model: model,
                   display: { $0 >= 1 - 1e-4 ? "Any" : "\(Int(($0 * 100).rounded()))" })
        EditSlider("Softness", value: r.softness, range: SliderRange.unit, defaultValue: 0.5, model: model)
        Toggle("On", isOn: r.isEnabled).toggleStyle(.switch).controlSize(.small)
    }
}
// MARK: - Warp

/// Resolve's Color Warper: a mesh of 12 spokes by 4 rings over the wheel and the photo's colours.
/// Drag a node to move the colours there (and round it, by Reach); the selected node's Lightness
/// lightens or darkens them. Double-click a node to put it back.
struct StudioWarpPage: View {
    @ObservedObject var model: MacEditorModel
    @ObservedObject var probe: StudioProbe
    @State private var selected: ColorWarp.Node?
    @AppStorage("editor.warpReach") private var reach = 0.35
    @State private var start: (node: ColorWarp.Node, warp: ColorWarp, home: SIMD2<Double>, screen: CGPoint)?
    @State private var dragID = UUID()
    private static let space = "warpWheel"

    init(model: MacEditorModel) {
        self.model = model
        probe = model.studioProbe
    }

    private var warp: ColorWarp { model.studio.warp }

    var body: some View {
        GeometryReader { geo in
            let r = min(geo.size.width, geo.size.height) / 2
            ZStack(alignment: .topLeading) {
                StudioWheel.background(dots: probe.dots, radius: r)
                Canvas { ctx, _ in mesh(&ctx, radius: r) }
                    .frame(width: r * 2, height: r * 2)
                    .allowsHitTesting(false)
                StudioWheel.hoverMark(probe.hovered, radius: r)
                ForEach(ColorWarp.Node.all, id: \.self) { node in
                    nodeHandle(node, radius: r)
                }
            }
            .frame(width: r * 2, height: r * 2)
            .coordinateSpace(name: Self.space)
            .frame(maxWidth: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        EditSlider("Reach", value: $reach, range: SliderRange.unit, defaultValue: 0.35, model: model)
            .help("How far a drag carries to the nodes round the one dragged")
        if let node = selected {
            SectionHeader("Node · \(node.spoke * 30)° · ring \(node.ring)")
            EditSlider("Hue", value: nodePolar(node, \.hue), range: -90...90, model: model, display: { v in
                let d = Int(v.rounded())
                return d == 0 ? "0°" : String(format: "%+d°", d)
            })
            EditSlider("Saturation", value: nodePolar(node, \.saturation), range: 0...2, defaultValue: 1, model: model,
                       display: { String(format: "×%.2f", $0) })
            EditSlider("Lightness", value: Binding(
                get: { warp[node].z },
                set: { v in
                    var studio = model.studio
                    studio.warp[node].z = v
                    model.studio = studio
                }), model: model, display: { String(format: "%+.2f EV", $0) })
            HStack {
                Button("Reset Node") { set(node, .zero) }.disabled(warp[node] == .zero)
                Spacer()
                Text("\(warp.movedNodes) moved").font(.caption).foregroundStyle(.secondary)
            }
            .controlSize(.small)
        }
        Note("Drag a node to move the colours there round the wheel (hue) or in and out (saturation); the rings nearer the middle are the paler colours. Double-click a node to put it back.")
    }

    /// A node's place as a turn from its spoke (degrees) and a share of its ring's chroma, for its
    /// sliders: the selected node alone, without Reach.
    private struct Polar { var hue: Double, saturation: Double }

    private func nodePolar(_ node: ColorWarp.Node, _ part: WritableKeyPath<Polar, Double>) -> Binding<Double> {
        let homeHue = Double(node.spoke) * 30, homeChroma = Double(node.ring) * ColorWarp.ringChroma
        func polar() -> Polar {
            let p = position(node)
            var h = atan2(p.y, p.x) * 180 / .pi
            if h < 0 { h += 360 }
            return Polar(hue: ColorStudio.hueOffset(h / 360, homeHue / 360) * 360, saturation: hypot(p.x, p.y) / homeChroma)
        }
        return Binding(get: { polar()[keyPath: part] }, set: { v in
            var q = polar()
            q[keyPath: part] = v
            let a = (homeHue + q.hue) * .pi / 180, c = homeChroma * max(q.saturation, 0)
            let o = SIMD2(c * cos(a), c * sin(a)) - node.home
            set(node, SIMD3(o.x, o.y, warp[node].z))
        })
    }

    private func set(_ node: ColorWarp.Node, _ value: SIMD3<Double>) {
        var studio = model.studio
        studio.warp[node] = value
        model.studio = studio
    }

    private func position(_ node: ColorWarp.Node) -> SIMD2<Double> {
        let o = warp[node]
        return node.home + SIMD2(o.x, o.y)
    }

    private func mesh(_ ctx: inout GraphicsContext, radius r: CGFloat) {
        func pt(_ n: ColorWarp.Node) -> CGPoint {
            let p = position(n)
            return StudioWheel.point(a: p.x, b: p.y, radius: r)
        }
        let centre = CGPoint(x: r, y: r)
        var lines = Path()
        for ring in 1...ColorWarp.rings {
            for spoke in 0..<ColorWarp.spokes {
                let n = ColorWarp.Node(spoke: spoke, ring: ring)
                lines.move(to: pt(n))
                lines.addLine(to: pt(ColorWarp.Node(spoke: spoke + 1, ring: ring)))
            }
        }
        for spoke in 0..<ColorWarp.spokes {
            lines.move(to: centre)
            for ring in 1...ColorWarp.rings { lines.addLine(to: pt(ColorWarp.Node(spoke: spoke, ring: ring))) }
        }
        ctx.stroke(lines, with: .color(.white.opacity(0.55)), lineWidth: 1)
        // Where each moved node came from.
        for n in ColorWarp.Node.all where warp[n] != .zero {
            let home = StudioWheel.point(a: n.home.x, b: n.home.y, radius: r)
            var p = Path()
            p.move(to: home)
            p.addLine(to: pt(n))
            ctx.stroke(p, with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            ctx.fill(Path(ellipseIn: CGRect(x: home.x - 1.5, y: home.y - 1.5, width: 3, height: 3)), with: .color(.white.opacity(0.4)))
        }
        ctx.fill(Path(ellipseIn: CGRect(x: r - 3, y: r - 3, width: 6, height: 6)), with: .color(.white))
    }

    private func nodeHandle(_ node: ColorWarp.Node, radius r: CGFloat) -> some View {
        let p = position(node)
        let moved = warp[node] != .zero
        let hue = Double(node.spoke) * 30
        return Circle()
            .fill(moved ? StudioWheel.color(hue: hypot(p.x, p.y) > 1e-4 ? atan2(p.y, p.x) * 180 / .pi : hue,
                                            chroma: hypot(p.x, p.y)) : Color.black.opacity(0.4))
            .overlay(Circle().strokeBorder(selected == node ? Color.lightsmith : .white, lineWidth: selected == node ? 2 : 1))
            .frame(width: selected == node ? 11 : 8, height: selected == node ? 11 : 8)
            .contentShape(Rectangle().inset(by: -3))
            .position(StudioWheel.point(a: p.x, b: p.y, radius: r))
            .onTapGesture(count: 2) { set(node, .zero) }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
                .onChanged { g in
                    if model.activeControl != dragID { model.setDragging(dragID) }
                    if start?.node != node {
                        let home = position(node)
                        start = (node, warp, home, StudioWheel.point(a: home.x, b: home.y, radius: r))
                    }
                    selected = node
                    guard let from = start?.screen else { return }
                    drag(to: StudioWheel.ab(CGPoint(x: from.x + g.translation.width * WheelPaint.dragSpeed,
                                                    y: from.y + g.translation.height * WheelPaint.dragSpeed), radius: r))
                }
                .onEnded { _ in
                    start = nil
                    model.setDragging(nil)
                })
            .simultaneousGesture(TapGesture().onEnded { selected = node })
    }

    /// The dragged node to `target`, and its neighbours part of the way, by Reach (a Gaussian over
    /// steps round the mesh; the middle stays put).
    private func drag(to target: SIMD2<Double>) {
        guard let start else { return }
        let delta = target - start.home
        var w = start.warp
        let sigma = max(reach, 0.001) * 1.6
        for n in ColorWarp.Node.all {
            var ds = abs(n.spoke - start.node.spoke)
            ds = min(ds, ColorWarp.spokes - ds)
            let dr = abs(n.ring - start.node.ring)
            let d2 = Double(ds * ds + dr * dr)
            let k = n == start.node ? 1 : (reach < 0.01 ? 0 : exp(-d2 / (2 * sigma * sigma)))
            guard k > 0.01 else { continue }
            let o = start.warp[n]
            w[n] = SIMD3(o.x + delta.x * k, o.y + delta.y * k, o.z)
        }
        var studio = model.studio
        studio.warp = w
        model.studio = studio
    }
}

// MARK: - Curves

/// A curve on the Refinery's Curves page: one of the stock's tone curves (`ToneCurves`: Luma and
/// the channels, on sRGB-encoded values) or the colour editor's six (`ColorCurve.Kind`, in Oklab).
/// Every one is drawn the same way: across, what it reads; up or down, what it changes; flat
/// through the middle, nothing.
enum CurveChoice: Hashable, Identifiable {
    case tone(ToneCurves.Kind)
    case colour(ColorCurve.Kind)

    var id: String {
        switch self {
        case .tone(let k): return "tone." + k.rawValue
        case .colour(let k): return "colour." + k.rawValue
        }
    }

    var title: String {
        switch self {
        case .tone(let k): return k.title
        case .colour(let k): return k.title
        }
    }

    var periodic: Bool {
        if case .colour(let k) = self { return k.periodic }
        return false
    }

    var isTone: Bool {
        if case .tone = self { return true }
        return false
    }

    var effect: String {
        switch self {
        case .tone(.luma): return "Lightens or darkens by brightness, keeping each colour's hue and saturation"
        case .tone(let k): return "Raises or lowers the \(k.rawValue) channel by its own level"
        case .colour(let k): return k.effect
        }
    }

    /// Where a colour (linear sRGB) sits across the curve.
    func x(linear: SIMD3<Double>) -> Double {
        let e = SIMD3(SRGB.encode(max(linear.x, 0)), SRGB.encode(max(linear.y, 0)), SRGB.encode(max(linear.z, 0)))
        switch self {
        case .tone(.luma): return SRGB.luma(e.x, e.y, e.z)
        case .tone(.red): return e.x
        case .tone(.green): return e.y
        case .tone(.blue): return e.z
        case .colour(let k):
            let p = Oklab.lch(linear: linear)
            return k.x(l: p.l, c: p.c, h: p.h)
        }
    }

    /// What the curve runs across, for its backdrop.
    var stops: [Color] {
        switch self {
        case .tone(.luma): return [Color(white: 0.02), Color(white: 0.98)]
        case .tone(.red): return [.black, Color(.sRGB, red: 1, green: 0.15, blue: 0.1)]
        case .tone(.green): return [.black, Color(.sRGB, red: 0.2, green: 0.9, blue: 0.25)]
        case .tone(.blue): return [.black, Color(.sRGB, red: 0.2, green: 0.4, blue: 1)]
        case .colour(.hueHue), .colour(.hueSat), .colour(.hueLum):
            return stride(from: 0.0, through: 360, by: 20).map { StudioWheel.color(hue: $0, chroma: 0.13, lightness: 0.68) }
        case .colour(.lumSat):
            return [Color(white: 0.02), Color(white: 0.98)]
        case .colour(.satSat), .colour(.satLum):
            return [Color(white: 0.55), StudioWheel.color(hue: 40, chroma: 0.12), StudioWheel.color(hue: 30, chroma: 0.3, lightness: 0.65)]
        }
    }

    /// A point's place and effect in words, while it's dragged.
    func readout(_ p: ColorCurve.Point) -> String {
        switch self {
        case .tone:
            let out = p.x + p.y * ToneCurves.reach
            return "In \(Int((p.x * 100).rounded())) · out \(Int((out * 100).rounded()))"
        case .colour(let kind):
            let across: String
            switch kind {
            case .hueHue, .hueSat, .hueLum: across = "\(Int((p.x * 360).rounded()))°"
            case .lumSat: across = "L \(Int((p.x * 100).rounded()))"
            case .satSat, .satLum: across = "S \(Int((p.x * 100).rounded()))"
            }
            let effect: String
            switch kind {
            case .hueHue: effect = String(format: "%+.0f°", p.y * 60)
            case .hueSat, .lumSat, .satSat: effect = String(format: "×%.2f", 1 + p.y)
            case .hueLum, .satLum: effect = String(format: "%+.2f EV", p.y)
            }
            return "\(across) · \(effect)"
        }
    }
}

/// The Refinery's curves: the stock's tone curves (Luma, Red, Green, Blue), then Resolve's six
/// colour curves. Pick one, then click on it to add a point, drag points to bend it (out of the
/// box, down or up, to delete one). The dropper marks a colour from the photo on the curve; the
/// pointer's colour shows as a line.
struct StudioCurvesPage: View {
    @ObservedObject var model: MacEditorModel
    @ObservedObject var probe: StudioProbe
    /// The panel's width: the curve grows a little taller with it.
    @State private var curveWidth: CGFloat = 320

    init(model: MacEditorModel) {
        self.model = model
        probe = model.studioProbe
    }

    var body: some View {
        let kinds = ColorCurve.Kind.allCases
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader("Tone", first: true)
            HStack(spacing: 4) {
                ForEach(ToneCurves.Kind.allCases) { chip(.tone($0)) }
            }
            SectionHeader("Colour")
            Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                GridRow {
                    ForEach(kinds.prefix(3)) { chip(.colour($0)) }
                }
                GridRow {
                    ForEach(kinds.suffix(3)) { chip(.colour($0)) }
                }
            }
        }
        .controlSize(.small)
        CurveEditor(model: model, probe: probe, choice: model.curveChoice)
            .frame(height: 110 + curveWidth * 0.2)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { curveWidth = $0 }
            .padding(.top, 6)
        HStack(spacing: 6) {
            Chip(title: model.pickingColor == .curvePoint ? "Click a colour" : "Add from Photo", systemImage: "eyedropper",
                 selected: model.pickingColor == .curvePoint) {
                model.pickingColor = model.pickingColor == .curvePoint ? nil : .curvePoint
            }
            Chip(title: "Flatten") { model.setCurve(model.curveChoice, ColorCurve()) }
                .disabled(model.curve(model.curveChoice).points.isEmpty)
        }
        .controlSize(.small)
        Note("\(model.curveChoice.title): \(model.curveChoice.effect.lowercased()). Click the curve to add a point; drag a point out of the box to delete it.")
    }

    private func chip(_ choice: CurveChoice) -> some View {
        Chip(title: choice.title, selected: model.curveChoice == choice, dot: !model.curve(choice).isFlat) {
            model.curveChoice = choice
        }
    }
}

private struct CurveEditor: View {
    @ObservedObject var model: MacEditorModel
    @ObservedObject var probe: StudioProbe
    let choice: CurveChoice
    @State private var dragging: Int?
    @State private var id = UUID()
    @State private var moved = false

    private var curve: ColorCurve { model.curve(choice) }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .topLeading) {
                backdrop(size)
                Canvas { ctx, _ in draw(&ctx, size) }
                    .allowsHitTesting(false)
                if let hovered = probe.hovered {
                    let x = choice.x(linear: hovered.linear) * size.width
                    Rectangle().fill(Color.white.opacity(0.8)).frame(width: 1, height: size.height)
                        .offset(x: x)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.15)))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in changed(g, size) }
                .onEnded { g in ended(g, size) })
        }
    }

    /// What the curve runs across, dimmed so the curve reads.
    @ViewBuilder private func backdrop(_ size: CGSize) -> some View {
        ZStack {
            LinearGradient(colors: choice.stops, startPoint: .leading, endPoint: .trailing)
            LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0.25), .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
    }

    private func screen(_ p: ColorCurve.Point, _ size: CGSize) -> CGPoint {
        CGPoint(x: p.x * size.width, y: (1 - (p.y + 1) / 2) * size.height)
    }

    private func value(_ q: CGPoint, _ size: CGSize) -> ColorCurve.Point {
        .init(x: min(max(q.x / size.width, 0), 1), y: min(max(1 - 2 * q.y / size.height, -1), 1))
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize) {
        var grid = Path()
        for i in 1..<4 {
            let x = size.width * CGFloat(i) / 4
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: size.height))
        }
        for y in [0.25, 0.75] {
            grid.move(to: CGPoint(x: 0, y: size.height * y))
            grid.addLine(to: CGPoint(x: size.width, y: size.height * y))
        }
        ctx.stroke(grid, with: .color(.white.opacity(0.08)), lineWidth: 1)
        var mid = Path()
        mid.move(to: CGPoint(x: 0, y: size.height / 2))
        mid.addLine(to: CGPoint(x: size.width, y: size.height / 2))
        ctx.stroke(mid, with: .color(.white.opacity(0.3)), lineWidth: 1)
        let n = 160
        var line = Path()
        for i in 0...n {
            let x = Double(i) / Double(n)
            let y = min(max(curve.value(at: x, periodic: choice.periodic), -1), 1)
            let p = screen(.init(x: x, y: y), size)
            if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
        }
        ctx.stroke(line, with: .color(.white), lineWidth: 1.6)
        for (i, p) in curve.points.enumerated() {
            let s = screen(p, size)
            let r: CGFloat = dragging == i ? 5 : 4
            ctx.fill(Path(ellipseIn: CGRect(x: s.x - r, y: s.y - r, width: 2 * r, height: 2 * r)),
                     with: .color(dragging == i ? Color.lightsmith : .white))
            ctx.stroke(Path(ellipseIn: CGRect(x: s.x - r, y: s.y - r, width: 2 * r, height: 2 * r)), with: .color(.black.opacity(0.6)), lineWidth: 1)
        }
        if let i = dragging, curve.points.indices.contains(i) {
            let p = curve.points[i]
            let text = Text(choice.readout(p)).font(.caption2.monospacedDigit()).foregroundStyle(.white)
            ctx.draw(text, at: CGPoint(x: min(max(screen(p, size).x, 50), size.width - 50), y: 10))
        }
    }

    private func changed(_ g: DragGesture.Value, _ size: CGSize) {
        if dragging == nil, !moved {
            // Grab the nearest point under the press.
            let near = curve.points.enumerated().map { ($0.offset, hypot(screen($0.element, size).x - g.startLocation.x,
                                                                         screen($0.element, size).y - g.startLocation.y)) }
                .filter { $0.1 <= 9 }.min { $0.1 < $1.1 }
            if let near { dragging = near.0 }
        }
        guard hypot(g.translation.width, g.translation.height) > 1 else { return }
        moved = true
        guard let i = dragging else { return }
        if model.activeControl != id { model.setDragging(id) }
        var c = curve
        guard c.points.indices.contains(i) else { return }
        c.points[i] = value(g.location, size)
        // Kept in order: the dragged point stops at its neighbours.
        let lo = i > 0 ? c.points[i - 1].x + 0.005 : 0, hi = i < c.points.count - 1 ? c.points[i + 1].x - 0.005 : 1
        c.points[i].x = min(max(c.points[i].x, lo), hi)
        model.setCurve(choice, c)
    }

    private func ended(_ g: DragGesture.Value, _ size: CGSize) {
        defer { dragging = nil; moved = false; model.setDragging(nil) }
        if let i = dragging, moved {
            // Dragged out of the box: deleted.
            if g.location.y < -24 || g.location.y > size.height + 24 {
                var c = curve
                if c.points.indices.contains(i) { c.points.remove(at: i) }
                model.setCurve(choice, c)
            }
            return
        }
        guard dragging == nil, !moved else { return }
        // A click off the points: one there, on the curve as it is.
        model.addCurvePoint(x: value(g.location, size).x, on: choice)
    }
}
