import FujiDropKit
import SwiftUI

/// The photo in the editor. Fitted to the view; a click zooms to 100 % round the point clicked
/// (another click fits it again), and a drag pans while zoomed. Zoomed in, the visible area is
/// drawn from the full RAW over the preview once it's still. In crop mode the whole picture
/// shows under the crop frame; with the dropper armed, a click sets white balance. With the
/// scopes' Area armed, a drag marks the part of the picture the scopes measure (a click goes
/// back to measuring the view); the area stays outlined over the picture. Comparing (Y),
/// Before shows left of a divider dragged across the picture and the edit right of it.
struct EditorCanvas: View {
    @ObservedObject var model: MacEditorModel
    @ObservedObject var picture: MacEditorPicture
    /// The Library's preview of the variant, shown until the editor's first picture.
    let placeholder: LibraryListing.VariantEntry?
    @Environment(\.displayScale) private var displayScale
    @State private var zoomed = false
    /// The point of the picture at the view's centre while zoomed (normalized).
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var panStart: CGPoint?
    /// The scopes' area being dragged out (normalized in the picture); gone if the drag is
    /// cancelled.
    @GestureState private var areaDrag: CGRect?
    @State private var cropControl = UUID()
    /// Where the split's divider sits, across the canvas (0…1), kept from photo to photo.
    @State private var split: CGFloat = 0.5

    /// Round the picture; the viewer keeps the same, so the photo stays put between them.
    static let margin: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                if let image = picture.preview {
                    picture(image, in: size)
                } else {
                    PreviewImage(entry: placeholder, pixels: 1920, contentMode: .fit)
                        .padding(Self.margin)
                }
                overlays
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(.named(Self.space))
            .clipped()
            .onChange(of: size, initial: true) {
                model.setViewPixels(CGSize(width: (size.width - 2 * Self.margin) * displayScale,
                                           height: (size.height - 2 * Self.margin) * displayScale))
            }
        }
        .onChange(of: model.photo) { zoomed = false; center = CGPoint(x: 0.5, y: 0.5) }
        .onChange(of: model.cropping) { if model.cropping { zoomed = false } }
    }

    // MARK: Picture

    @ViewBuilder private func picture(_ image: CGImage, in size: CGSize) -> some View {
        let space = CGSize(width: max(size.width - 2 * Self.margin, 1), height: max(size.height - 2 * Self.margin, 1))
        let fitted = Self.fit(CGSize(width: image.width, height: image.height), in: space)
        let shown = zoomed && !model.cropping ? CGSize(width: fitted.width * zoomScale(fitted), height: fitted.height * zoomScale(fitted)) : fitted
        let origin = origin(shown: shown, view: size)
        let frame = CGRect(origin: origin, size: shown)
        ZStack(alignment: .topLeading) {
            layer(image, detail: picture.detail, shown: shown)
            if let before = splitBefore {
                // Over the edit, cut off at the divider; the same size and crop, so they line up.
                layer(before, detail: picture.beforeDetail, shown: shown)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: dividerX(frame: frame, view: size) - frame.minX)
                    }
                    .allowsHitTesting(false)
            }
            if model.cropping, let source = model.source {
                CropOverlay(crop: $model.settings.shownCrop,
                            aspect: model.cropAspect(imageSize: model.settings.orientedSize(source.size)))
                    .frame(width: shown.width, height: shown.height)
                    // One undo step per drag of the frame.
                    .simultaneousGesture(DragGesture(minimumDistance: 1)
                        .onChanged { _ in if model.activeControl != cropControl { model.setDragging(cropControl) } }
                        .onEnded { _ in model.setDragging(nil) })
            }
            if let handles = model.gradientHandles, let source = model.source {
                GradientHandles(model: model, layer: handles.layer, selection: handles.selection, gradient: handles.gradient,
                                settings: model.settings, size: source.size, shown: shown)
                    .frame(width: shown.width, height: shown.height)
            }
            if model.brushTarget != nil, let source = model.source {
                BrushPainter(model: model, settings: model.settings, size: source.size, shown: shown)
                    .frame(width: shown.width, height: shown.height)
            }
            if let target = model.selectTarget, let source = model.source {
                SmartSelectStrokes(model: model, selected: target.selected, settings: model.settings, size: source.size, shown: shown)
                    .frame(width: shown.width, height: shown.height)
            } else if model.selectedObjectNeedsMatting {
                // Left before its edge was refined: refined now.
                Color.clear.allowsHitTesting(false).onAppear { model.matteIfNeeded() }
            }
            if !model.cropping, let area = areaDrag ?? model.scopeRegion {
                ScopeAreaOutline()
                    .frame(width: max(area.width * shown.width, 1), height: max(area.height * shown.height, 1))
                    .offset(x: area.minX * shown.width, y: area.minY * shown.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: shown.width, height: shown.height)
        .position(x: frame.midX, y: frame.midY)
        .contentShape(Rectangle())
        .gesture(model.cropping ? nil : pointer(frame: frame, fitted: fitted, view: size))
        .onChange(of: Self.visibleRect(frame, view: size), initial: true) { _, rect in model.setVisibleRect(rect) }
        .pointerStyle(model.pickingNeutral || model.selectingScopeRegion ? .rectSelection : nil)
        if splitBefore != nil { divider(frame: frame, view: size) }
    }

    // MARK: Split

    /// Before for the split, when it's on and rendered.
    private var splitBefore: CGImage? { model.comparing ? picture.before : nil }

    /// The divider's x in the canvas: `split` of the way across, kept on the part of the
    /// picture that's on screen.
    private func dividerX(frame: CGRect, view: CGSize) -> CGFloat {
        let lo = max(frame.minX, 0), hi = min(frame.maxX, view.width)
        return min(max(split * view.width, lo), hi)
    }

    /// The line between Before and the edit, with a grip; dragged anywhere along it. A
    /// double-click puts it back in the middle.
    private func divider(frame: CGRect, view: CGSize) -> some View {
        let x = dividerX(frame: frame, view: view)
        let top = max(frame.minY, 0), bottom = min(frame.maxY, view.height)
        return ZStack {
            Rectangle()
                .fill(.white)
                .frame(width: 2)
                .shadow(color: .black.opacity(0.5), radius: 2)
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.black.opacity(0.75))
                .frame(width: 28, height: 28)
                .background(.white, in: Circle())
                .shadow(color: .black.opacity(0.4), radius: 3)
            VStack {
                HStack(spacing: 0) {
                    pill("Before").padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .trailing)
                    pill("After").padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer()
            }
            .frame(width: 220)
            .padding(.top, 10)
            .allowsHitTesting(false)
        }
        .frame(width: 24, height: max(bottom - top, 0))
        .contentShape(Rectangle())
        .pointerStyle(.columnResize)
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { g in
                // Kept on the picture by `dividerX`.
                if view.width > 0 { split = min(max(g.location.x / view.width, 0), 1) }
            })
        .onTapGesture(count: 2) { split = 0.5 }
        .position(x: x, y: (top + bottom) / 2)
    }

    private static let space = "editorCanvas"

    /// A picture at `shown`'s size and, zoomed in, its sharp area from the full RAW over it.
    private func layer(_ image: CGImage, detail: (image: CGImage, rect: CGRect)?, shown: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: shown.width, height: shown.height)
            if let detail {
                Image(decorative: detail.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: detail.rect.width * shown.width, height: detail.rect.height * shown.height)
                    .offset(x: detail.rect.minX * shown.width, y: detail.rect.minY * shown.height)
            }
        }
        .frame(width: shown.width, height: shown.height, alignment: .topLeading)
    }

    /// 100 %: one RAW pixel to each screen pixel.
    private func zoomScale(_ fitted: CGSize) -> CGFloat {
        guard let source = model.source else { return 2 }
        let full = model.settings.finishedSize(of: source.size)
        let k = max(full.width, full.height) / displayScale / max(fitted.width, fitted.height)
        return max(k, 1)
    }

    /// Where the picture's top-left sits: centred when it fits, else round `center`, never
    /// leaving empty space at an edge.
    private func origin(shown: CGSize, view: CGSize) -> CGPoint {
        func axis(_ length: CGFloat, _ viewLength: CGFloat, _ c: CGFloat) -> CGFloat {
            guard length > viewLength else { return (viewLength - length) / 2 }
            return min(0, max(viewLength - length, viewLength / 2 - c * length))
        }
        return CGPoint(x: axis(shown.width, view.width, center.x), y: axis(shown.height, view.height, center.y))
    }

    private static func visibleRect(_ frame: CGRect, view: CGSize) -> CGRect {
        let v = frame.intersection(CGRect(origin: .zero, size: view))
        guard !v.isNull, frame.width > 0, frame.height > 0 else { return PhotoEngine.wholePicture }
        let r = CGRect(x: (v.minX - frame.minX) / frame.width, y: (v.minY - frame.minY) / frame.height,
                       width: v.width / frame.width, height: v.height / frame.height)
        // Rounded, so sub-pixel jitter doesn't ask for new renders.
        func q(_ x: CGFloat) -> CGFloat { (x * 2000).rounded() / 2000 }
        return CGRect(x: q(r.minX), y: q(r.minY), width: q(r.width), height: q(r.height))
    }

    /// A click (no movement) zooms or picks white balance; a drag pans while zoomed, or marks the
    /// scopes' area while that's armed.
    private func pointer(frame: CGRect, fitted: CGSize, view: CGSize) -> some Gesture {
        // `g.location` is in the canvas's space (the gesture is on the positioned picture, which
        // fills the canvas), so it's taken from the picture's frame there: a picture narrower
        // than the canvas (portrait) sits away from its left edge.
        func inPicture(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
        }
        func clamped(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1)) }
        func area(_ g: DragGesture.Value) -> CGRect {
            let a = clamped(inPicture(g.startLocation)), b = clamped(inPicture(g.location))
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        }
        return DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($areaDrag) { g, drag, _ in
                if model.selectingScopeRegion { drag = area(g) }
            }
            .onChanged { g in
                guard !model.selectingScopeRegion, zoomed, hypot(g.translation.width, g.translation.height) > 3 else { return }
                let start = panStart ?? center
                if panStart == nil { panStart = start }
                center = CGPoint(x: min(max(start.x - g.translation.width / frame.width, 0), 1),
                                 y: min(max(start.y - g.translation.height / frame.height, 0), 1))
            }
            .onEnded { g in
                defer { panStart = nil }
                if model.selectingScopeRegion {
                    // A few points across at least (fewer is a click: back to the view), so even at 100 % it
                    // spans some of the preview's pixels.
                    let dragged = area(g)
                    model.scopeRegion = dragged.width * frame.width >= 8 && dragged.height * frame.height >= 8 ? dragged : nil
                    return
                }
                guard hypot(g.translation.width, g.translation.height) <= 3 else { return }
                let p = inPicture(g.location)
                guard p.x >= 0, p.x <= 1, p.y >= 0, p.y <= 1 else { return }
                if model.pickingNeutral {
                    model.pickNeutral(at: p)
                } else if zoomed {
                    zoomed = false
                } else {
                    center = p
                    zoomed = true
                }
            }
    }

    private static func fit(_ image: CGSize, in space: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return space }
        let k = min(space.width / image.width, space.height / image.height)
        return CGSize(width: image.width * k, height: image.height * k)
    }

    // MARK: Overlays

    @ViewBuilder private var overlays: some View {
        VStack {
            HStack(spacing: 8) {
                if model.showingOriginal { pill("Before") }
                if model.readOnly {
                    pill("View only").help("Edited in a newer Keepers: you can look, but changes here aren't saved.")
                }
                if zoomed, !model.cropping { pill("100 %") }
                if model.pickingNeutral { pill("Click something grey") }
                if model.selectingScopeRegion { pill("Drag over the part for the scopes to measure") }
                Spacer()
                WorkingIndicator(active: model.isWorking)
            }
            if let message = model.message {
                Text(message.text)
                    .font(.callout)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(message.isError ? AnyShapeStyle(Color.red.opacity(0.75)) : AnyShapeStyle(.ultraThinMaterial),
                                in: Capsule())
                    .onTapGesture { model.dismissMessage() }
            }
            Spacer()
        }
        .padding(16)
        .allowsHitTesting(model.message != nil)
        if model.isSelectingObject || model.matting {
            VStack {
                Spacer()
                SelectObjectBar(model: model)
            }
            .padding(16)
        }
        switch model.phase {
        case .loading:
            VStack(spacing: 8) {
                if let p = model.downloadProgress {
                    ProgressView(value: p).frame(width: 160)
                    Text("Downloading the original…").font(.callout).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .padding(16)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        default:
            // A photo that can't be opened stays in view (the placeholder): `EditorStage` puts
            // why, and the way to fix it, over it.
            EmptyView()
        }
    }

    private func pill(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
    }
}

/// The scopes' area over the picture: a thin white line with a dark edge, so it shows on light
/// and dark alike, and dashed, so it doesn't read as part of the photo.
private struct ScopeAreaOutline: View {
    var body: some View {
        ZStack {
            Rectangle().stroke(Color.black.opacity(0.6), lineWidth: 3)
            Rectangle().stroke(Color.white, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
    }
}

/// A small spinner while the editor is still getting the picture ready (`MacEditorModel.isWorking`):
/// shown only once the work has gone on a moment, so quick renders don't flicker it.
private struct WorkingIndicator: View {
    let active: Bool
    @State private var shown = false

    var body: some View {
        ZStack {
            if shown {
                ProgressView()
                    .controlSize(.small)
                    .padding(7)
                    .background(.ultraThinMaterial, in: Circle())
                    .help("Still getting the picture ready")
                    .transition(.opacity)
            }
        }
        .task(id: active) {
            if active {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
            withAnimation(.easeInOut(duration: 0.2)) { shown = active }
        }
    }
}

/// A gradient's handles over the picture (docs/MASKS-PLAN.md M5 step 2). Linear: a line where
/// it's full and one where it's gone, a handle on each, and one between them that moves both.
/// Radial: its ellipse (and, dashed, where its feather starts), a handle in the middle that moves
/// it, one on its long axis that sizes and turns it, and one on its short axis that sizes that.
/// Kept in the decode's coordinates (`MaskGradient`), drawn through the crop, straighten and
/// turns (`EditRenderer.shownPoint`). One undo step per drag.
/// Drawing on the decode over the picture on screen (the gradients' handles, the brush, an
/// object's clicks and strokes): points mapped through the crop, straighten and turns
/// (`EditRenderer.shownPoint`, `decodedPoint`).
private protocol DrawnOverPicture {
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

private struct GradientHandles: View, DrawnOverPicture {
    @ObservedObject var model: MacEditorModel
    let layer: UUID
    let selection: UUID
    let gradient: MaskGradient
    let settings: EditSettings
    /// The decoded picture's size, pixels.
    let size: CGSize
    /// The picture's size on screen, points.
    let shown: CGSize
    @State private var control = UUID()
    /// The gradient as the drag started, and where (decode pixels), for a move.
    @State private var start: (MaskGradient, CGPoint)?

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
        .onDisappear { if model.activeControl == control { model.setDragging(nil) } }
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
        Circle()
            .fill(big ? Color.accentColor : .white)
            .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
            .frame(width: big ? 12 : 10, height: big ? 12 : 10)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .padding(6)
            .contentShape(Circle())
            .position(p)
            .help(help)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("gradient"))
                .onChanged { g in
                    if start == nil { start = (gradient, pixels(inDecode(g.startLocation))) }
                    if model.activeControl != control { model.setDragging(control) }
                    model.setGradient(update(g), layer: layer, selection: selection)
                }
                .onEnded { _ in
                    start = nil
                    model.setDragging(nil)
                })
            .pointerStyle(.grabIdle)
    }
}

/// Painting a brush selection (docs/MASKS-PLAN.md M5 step 3): a drag over the picture paints
/// (⌥: the opposite of the panel's Paint or Erase), and a circle the brush's size, its feather
/// dashed inside, follows the pointer. Points go to the decode's coordinates through the crop,
/// straighten and turns (`EditRenderer.decodedPoint`), as the gradients' do. One undo step per
/// stroke.
private struct BrushPainter: View, DrawnOverPicture {
    @ObservedObject var model: MacEditorModel
    let settings: EditSettings
    /// The decoded picture's size, pixels.
    let size: CGSize
    /// The picture's size on screen, points.
    let shown: CGSize
    @State private var pointer: CGPoint?
    @State private var painting = false

    /// The brush's radius on screen at `p`: its share of the decode's long edge, through the
    /// crop's scale.
    private func radius(at p: CGPoint) -> CGFloat {
        let d = inDecode(p)
        let a = onScreen(d), b = onScreen(CGPoint(x: d.x + model.brushSize * long / size.width, y: d.y))
        return hypot(b.x - a.x, b.y - a.y)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
            if let pointer {
                let r = radius(at: pointer), inner = r * (1 - min(max(model.brushFeather, 0), 1))
                Circle()
                    .stroke(.white.opacity(0.9), lineWidth: 1.5)
                    .shadow(color: .black.opacity(0.6), radius: 1.5)
                    .frame(width: 2 * r, height: 2 * r)
                    .position(pointer)
                    .allowsHitTesting(false)
                if inner > 2 {
                    Circle()
                        .stroke(.white.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .frame(width: 2 * inner, height: 2 * inner)
                        .position(pointer)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(width: shown.width, height: shown.height)
        .onContinuousHover { phase in
            if case .active(let p) = phase { pointer = p } else if !painting { pointer = nil }
        }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                pointer = g.location
                if painting {
                    model.paintStroke(to: inDecode(g.location))
                } else {
                    painting = true
                    model.beginStroke(at: inDecode(g.location), flip: NSEvent.modifierFlags.contains(.option))
                }
            }
            .onEnded { _ in
                painting = false
                model.endStroke()
            })
        // Taken away mid-stroke (another tool, Before, the selection undone): the drag never ends.
        .onDisappear { if painting { model.endStroke() } }
        .pointerStyle(.rectSelection)
        .help(model.brushErases ? "Drag to erase; ⌥ to paint" : "Drag to paint; ⌥ to erase")
    }
}

/// Selecting an object over the picture (docs/MASKS-PLAN.md M5 step 4): a click selects what's
/// there, a stroke painted over something or around it selects that; then, with Add, a click adds
/// to the last object and a stroke adds another; with Remove (or ⌥ held), each leaves out what it's
/// over. The stroke shows while it's painted, then only what it selected. Points go to the
/// decode's coordinates through the crop, straighten and turns, as the brush's do.
private struct SmartSelectStrokes: View, DrawnOverPicture {
    @ObservedObject var model: MacEditorModel
    let selected: MaskSelected
    let settings: EditSettings
    /// The decoded picture's size, pixels.
    let size: CGSize
    /// The picture's size on screen, points.
    let shown: CGSize
    /// The stroke being painted, on screen.
    @State private var painted: [CGPoint] = []
    /// Whether ⌥ is held: Remove while it is.
    @State private var option = false

    /// The stroke's width on screen, points.
    private static let width: CGFloat = 14

    private var removing: Bool { model.selectRemoves != option }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
            if painted.count > 1 {
                Path { $0.addLines(painted) }
                    .stroke((removing ? Color.red : Color.white).opacity(0.55),
                            style: StrokeStyle(lineWidth: Self.width, lineCap: .round, lineJoin: .round))
                    .allowsHitTesting(false)
            }
        }
        .frame(width: shown.width, height: shown.height)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                if painted.isEmpty { painted = [g.startLocation] }
                if let last = painted.last, hypot(g.location.x - last.x, g.location.y - last.y) >= 3 { painted.append(g.location) }
            }
            .onEnded { g in
                let points = painted
                painted = []
                let travelled = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
                guard travelled > 6 else {
                    model.selectTap(at: inDecode(g.location), removing: removing)
                    return
                }
                model.selectStroke(MaskSelected.Stroke(points.map(inDecode), width: decodeWidth(at: points[0])), removing: removing)
            })
        .onModifierKeysChanged { _, keys in option = keys.contains(.option) }
        .onDisappear { model.finishSelecting() }
        .pointerStyle(.rectSelection)
    }

    /// The stroke's width as a share of the decode's long edge, measured at `p` on screen.
    private func decodeWidth(at p: CGPoint) -> Double {
        let a = pixels(inDecode(p)), b = pixels(inDecode(CGPoint(x: p.x + Self.width, y: p.y)))
        return hypot(b.x - a.x, b.y - a.y) / long
    }
}

/// The bar over the picture while an object's selected: what to do, Add or Remove, Start Over,
/// Cancel (Esc) and Done (Return); and while its edge is refined after, that.
private struct SelectObjectBar: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        HStack(spacing: 12) {
            if model.selecting || model.matting { ProgressView().controlSize(.small) }
            Text(hint).font(.callout).lineLimit(1)
            if model.isSelectingObject {
                Picker("", selection: $model.selectRemoves) {
                    Text("Add").tag(false)
                    Text("Remove").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(isEmpty)
                .help("Add: click or paint to select more. Remove: click or paint over what to leave out. Hold ⌥ to switch for a moment.")
                Button("Start Over") { model.startSelectionOver() }
                    .disabled(isEmpty || model.selecting)
                Button("Cancel") { model.cancelSelecting() }
                    .help("Put the mask back as it was (Esc)")
                Button("Done") { model.finishSelecting() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.selecting)
                    .help("Keep this selection and refine its edge (Return)")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }

    private var isEmpty: Bool { model.selectTarget?.selected.isEmpty ?? true }

    private var hint: String {
        if !model.isSelectingObject { return "Refining the edge…" }
        if model.selecting { return model.selectModelLoaded ? "Selecting…" : "Loading the selection model…" }
        if isEmpty { return "Click the thing to select, paint over it, or circle it" }
        return model.selectRemoves ? "Click or paint over what to leave out" : "Click or paint over more to add it"
    }
}
