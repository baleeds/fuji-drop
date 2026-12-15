import Combine
import CoreGraphics
import LightsmithKit
import SwiftUI
import simd

// The colour editor's pages of the Color tool (`ColorStudio`; prototype): Editor (Capture One's
// ranges, on an Oklab wheel with the photo's colours scattered over it), Warp (Resolve's
// hue–saturation mesh) and Curves (Resolve's six).

// MARK: - The photo's colours

/// The picture as it reaches the colour editor (everything before it, `MacEditorModel
/// .refreshStudioProbe`), read into linear sRGB: its colours scattered on the wheels, the colour
/// under the pointer marked on them and on the curves, and what the dropper picks.
@MainActor
final class StudioProbe: ObservableObject {
    struct Dot { let a: Double, b: Double, color: Color }
    struct Hovered: Equatable { let l: Double, c: Double, h: Double, a: Double, b: Double }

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
            return Hovered(l: p.l, c: p.c, h: p.h, a: lab.y, b: lab.z)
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

    private var ranges: [ColorRange] { model.settings.colorStudio.ranges }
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
        var studio = model.settings.colorStudio
        guard let i = studio.ranges.firstIndex(where: { $0.id == id }) else { return }
        studio.ranges[i].isEnabled.toggle()
        model.settings.colorStudio = studio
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
                    for range in model.settings.colorStudio.ranges {
                        draw(range, selected: range.id == model.selectedRange, in: &ctx, radius: r)
                    }
                }
                .frame(width: r * 2, height: r * 2)
                .allowsHitTesting(false)
                StudioWheel.hoverMark(probe.hovered, radius: r)
                if let id = model.selectedRange, let range = model.settings.colorStudio.ranges.first(where: { $0.id == id }) {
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
        var studio = model.settings.colorStudio
        guard let i = studio.ranges.firstIndex(where: { $0.id == id }) else { return }
        change(&studio.ranges[i])
        model.settings.colorStudio = studio
    }

    /// A click on the wheel selects the range whose slice it's in (the narrowest first).
    private func select(at p: CGPoint, radius r: CGFloat) {
        let (h, c) = StudioWheel.hueChroma(p, radius: r)
        let hit = model.settings.colorStudio.ranges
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
        Binding(get: { model.settings.colorStudio.ranges.first { $0.id == id } ?? ColorRange(name: "", hue: 0) },
                set: { v in
                    var studio = model.settings.colorStudio
                    guard let i = studio.ranges.firstIndex(where: { $0.id == id }) else { return }
                    studio.ranges[i] = v
                    model.settings.colorStudio = studio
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
        // keeps texture; the Skin range's own shows only when an edit already uses it.
        let v = r.wrappedValue
        if v.name == ColorRange.Preset.skin.name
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
