import AppKit
import LightsmithKit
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
    /// Fitted, at 100 %, or on Portrait's person (`MacEditorModel.portraitZoom`).
    @State private var zoom = Zoom.fit
    private var zoomed: Bool { zoom != .fit }
    /// The point of the picture at the view's centre while zoomed (normalized).
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var panStart: CGPoint?
    /// The scopes' area being dragged out (normalized in the picture); gone if the drag is
    /// cancelled.
    @GestureState private var areaDrag: CGRect?
    /// Where the split's divider sits, across the canvas (0…1), kept from photo to photo, and
    /// while the editor's out (this view goes with it) and between launches.
    @AppStorage("editorSplit") private var savedSplit = 0.5
    /// The split while its divider is dragged, saved when the drag ends.
    @State private var draggedSplit: Double?
    private var split: Double { draggedSplit ?? savedSplit }

    /// Round the picture (Settings › General); the viewer keeps the same, so the photo stays put
    /// between them.
    @AppStorage(PhotoSurround.marginKey) private var margin = PhotoSurround.defaultMargin

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                if let image = picture.preview {
                    picture(image, in: size)
                } else {
                    PreviewImage(entry: placeholder, pixels: 1920, contentMode: .fit)
                        .padding(margin)
                }
                overlays
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(.named(Self.space))
            .clipped()
            .onChange(of: size, initial: true) { viewPixels(size) }
            .onChange(of: margin) { viewPixels(size) }
        }
        .onChange(of: model.photo) { zoom = .fit; center = CGPoint(x: 0.5, y: 0.5) }
        .onChange(of: model.cropping) { if model.cropping { zoom = .fit } }
        // Portrait's person: onto their face; All, another tool: back to fit from a face.
        .onChange(of: model.portraitZoom, initial: true) { _, face in
            withAnimation(.easeInOut(duration: 0.3)) {
                if let face {
                    center = CGPoint(x: face.midX, y: face.midY)
                    zoom = .face
                } else if zoom == .face {
                    zoom = .fit
                }
            }
        }
    }

    /// The picture's room in pixels, for the preview's size; and the whole canvas's, which the
    /// zoomed picture fills (margins too), for the sharp area's.
    private func viewPixels(_ size: CGSize) {
        model.setViewPixels(CGSize(width: max(size.width - 2 * margin, 1) * displayScale,
                                   height: max(size.height - 2 * margin, 1) * displayScale),
                            canvas: CGSize(width: max(size.width, 1) * displayScale, height: max(size.height, 1) * displayScale))
    }

    // MARK: Picture

    @ViewBuilder private func picture(_ image: CGImage, in size: CGSize) -> some View {
        let space = CGSize(width: max(size.width - 2 * margin, 1), height: max(size.height - 2 * margin, 1))
        let fitted = Self.fit(CGSize(width: image.width, height: image.height), in: space)
        let k = model.cropping ? 1 : scale(fitted, view: size)
        let shown = CGSize(width: fitted.width * k, height: fitted.height * k)
        let origin = origin(shown: shown, view: size)
        let frame = CGRect(origin: origin, size: shown)
        // Before over the edit, cut off at the divider; the same size and crop, so they line up.
        PictureLayers(image: image, detail: picture.detail, overlay: picture.overlay,
                      before: splitBefore.map { ($0, picture.beforeDetail, dividerX(frame: frame, view: size) - frame.minX) },
                      frame: frame, canvas: size)
            .frame(width: size.width, height: size.height)
            .allowsHitTesting(false)
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: shown.width, height: shown.height)
            if model.cropping, let source = model.source {
                CropOverlay(crop: $model.settings.shownCrop,
                            aspect: model.cropAspect(imageSize: model.settings.orientedSize(source.size)),
                            fine: model.straightening, dragging: { model.setDragging($0) })
                    .frame(width: shown.width, height: shown.height)
            }
            if model.straightening, !model.cropping {
                CropGrid(fine: true)
                    .frame(width: shown.width, height: shown.height)
            }
            if let handles = model.gradientHandles, let source = model.source {
                GradientHandles(gradient: handles.gradient, settings: model.settings, size: source.size, shown: shown,
                                change: { model.setGradient($0, layer: handles.layer, selection: handles.selection) },
                                dragging: { model.setDragging($0) })
                    .frame(width: shown.width, height: shown.height)
            }
            if model.brushTarget != nil, let source = model.source {
                BrushPainter(model: model, settings: model.settings, size: source.size, shown: shown)
                    .frame(width: shown.width, height: shown.height)
            }
            if let target = model.selectTarget, let source = model.source {
                SmartSelectStrokes(model: model, selected: target.selected, settings: model.settings, size: source.size, shown: shown)
                    .frame(width: shown.width, height: shown.height)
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
        // The pixel under the pointer, marked on the scopes (none outside the picture).
        .onContinuousHover(coordinateSpace: .named(Self.space)) { phase in
            guard case .active(let p) = phase, !model.shownScopes.isEmpty || model.readsPhotoColours
            else { return model.probe.point = nil }
            model.probe.area = model.scopeTarget
            model.probe.point = p.relative(to: frame)
        }
        .onChange(of: Self.visibleRect(frame, view: size), initial: true) { _, rect in model.setVisibleRect(rect) }
        .pointerStyle(model.pickingNeutral || model.pickingColor != nil || model.selectingScopeRegion ? .rectSelection : nil)
        if splitBefore != nil { divider(frame: frame, view: size) }
    }

    // MARK: Split

    /// Before for the split, when it's on and rendered.
    private var splitBefore: CGImage? { model.comparing ? picture.before : nil }

    /// The divider's x in the canvas: `split` of the way across, kept on the part of the
    /// picture that's on screen.
    private func dividerX(frame: CGRect, view: CGSize) -> CGFloat {
        let lo = max(frame.minX, 0), hi = min(frame.maxX, view.width)
        return min(max(CGFloat(split) * view.width, lo), hi)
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
                    pill(model.beforeLabel).lineLimit(1).padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .trailing)
                    pill("After").padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer()
            }
            .frame(width: 440)
            .padding(.top, 10)
            .allowsHitTesting(false)
        }
        .frame(width: 24, height: max(bottom - top, 0))
        .contentShape(Rectangle())
        .pointerStyle(.columnResize)
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
            .onChanged { g in
                // Kept on the picture by `dividerX`.
                if view.width > 0 { draggedSplit = Double(min(max(g.location.x / view.width, 0), 1)) }
            }
            .onEnded { _ in
                if let draggedSplit { savedSplit = draggedSplit }
                draggedSplit = nil
            })
        .onTapGesture(count: 2) { savedSplit = 0.5 }
        .position(x: x, y: (top + bottom) / 2)
    }

    private static let space = "editorCanvas"

    enum Zoom: Equatable {
        case fit, full
        /// Portrait's person's face (`MacEditorModel.portraitZoom`) fitting the view.
        case face
    }

    /// The zoom's scale on the fitted picture: 1, 100 %, or what fits a face's square in the
    /// view, never past 200 %.
    private func scale(_ fitted: CGSize, view: CGSize) -> CGFloat {
        switch zoom {
        case .fit: return 1
        case .full: return zoomScale(fitted)
        case .face:
            guard let square = model.portraitZoom else { return 1 }
            return PortraitStrip.zoom(toFit: square, fitted: fitted, view: view, full: zoomScale(fitted))
        }
    }

    /// 100 %: one RAW pixel to each screen pixel.
    private func zoomScale(_ fitted: CGSize) -> CGFloat {
        guard let source = model.source else { return 2 }
        return fullZoom(finished: model.settings.finishedSize(of: source.size), fitted: fitted, displayScale: displayScale)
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
        func inPicture(_ point: CGPoint) -> CGPoint { point.relative(to: frame) }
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
                } else if model.pickingColor != nil {
                    model.pickColor(at: p)
                } else if zoomed {
                    zoom = .fit
                } else {
                    center = p
                    zoom = .full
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
                if model.showingOriginal { pill(model.beforeLabel) }
                // Whose picture it is while Claude's proposal is open (`ClaudeProposalMark` borders it).
                if model.proposal != nil {
                    if model.showsProposal {
                        pill("Claude's proposal · not applied", tint: ClaudeStyle.tint)
                    } else if !model.showingOriginal {
                        pill("Your edit · Claude's proposal is open")
                    }
                }
                if model.readOnly {
                    pill("View only").help("Edited in a newer version of Lightsmith: you can look, but changes here aren't saved.")
                }
                if zoom == .full, !model.cropping { pill("100 %") }
                if model.pickingNeutral { pill("Click something grey") }
                if model.pickingColor != nil { pill("Click a colour to edit") }
                if model.selectingScopeRegion { pill("Drag over the part for the scopes to measure") }
                Spacer()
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
        } else if model.isRemoving {
            VStack {
                Spacer()
                RemoveBar(model: model)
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

    /// A status label; on `tint` (white text) for one that mustn't be missed.
    private func pill(_ text: String, tint: Color? = nil) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.ultraThinMaterial), in: Capsule())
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

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
            if let pointer {
                BrushRing(center: pointer, radius: brushRadius(model.brushSize, at: pointer), feather: model.brushFeather)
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
/// to the last object and a stroke adds another; with Subtract (or ⌥ held), each leaves out what it's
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
    /// Whether ⌥ is held: Subtract while it is.
    @State private var option = false

    /// The stroke's width on screen, points.
    private static let width: CGFloat = 14

    private var subtracting: Bool { model.selectSubtracts != option }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
            if painted.count > 1 {
                Path { $0.addLines(painted) }
                    .stroke((subtracting ? Color.red : Color.white).opacity(0.55),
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
                    model.selectTap(at: inDecode(g.location), subtracting: subtracting)
                    return
                }
                model.selectStroke(MaskSelected.Stroke(points.map(inDecode), width: decodeWidth(at: points[0])), subtracting: subtracting)
            })
        .onModifierKeysChanged { _, keys in option = keys.contains(.option) }
        .pointerStyle(.rectSelection)
    }

    /// The stroke's width as a share of the decode's long edge, measured at `p` on screen.
    private func decodeWidth(at p: CGPoint) -> Double {
        let a = pixels(inDecode(p)), b = pixels(inDecode(CGPoint(x: p.x + Self.width, y: p.y)))
        return hypot(b.x - a.x, b.y - a.y) / long
    }
}

/// The bar over the picture while an object's selected: what to do, Add or Subtract, Start Over,
/// Cancel (Esc) and Done (Return); and while its edge is refined after, that.
private struct SelectObjectBar: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        HStack(spacing: 12) {
            if model.selecting || model.matting { ProgressView().controlSize(.small) }
            Text(hint).font(.callout).lineLimit(1)
            if model.isSelectingObject {
                Picker("", selection: $model.selectSubtracts) {
                    Text(MaskSelection.Mode.add.title).tag(false)
                    Text(MaskSelection.Mode.subtract.title).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(isEmpty)
                .help("Add: click or paint to select more. Subtract: click or paint over what to leave out. Hold ⌥ to switch for a moment.")
                Button("Start Over") { model.startSelectionOver() }
                    .disabled(isEmpty || model.selecting)
                Button("Cancel") { model.cancelSelecting() }
                    .help("Put the mask back as it was (Esc)")
                Button("Done") { model.doneSelecting() }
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
        return model.selectSubtracts ? "Click or paint over what to leave out" : "Click or paint over more to add it"
    }
}

/// The Remove tool's bar over the picture while its tab is open (docs/REMOVE-PLAN.md): what to
/// do; Object or Brush, Add or Subtract; Remove (↵) what's marked. Esc or ⌘Z clears what's
/// marked; ⌘Z then takes back removals, each whole.
private struct RemoveBar: View {
    @ObservedObject var model: MacEditorModel

    var body: some View {
        HStack(spacing: 12) {
            if model.selecting || model.filling != nil { ProgressView().controlSize(.small) }
            Text(hint).font(.callout).lineLimit(1)
            Picker("", selection: $model.removeMarking) {
                ForEach(RemoveMarking.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(!model.canSmartSelect)
            .help("Object: click, paint over or circle a thing and it's selected. Brush: exactly what's painted, for wires, dust and spots.")
            Picker("", selection: subtracts) {
                Text(MaskSelection.Mode.add.title).tag(false)
                Text(MaskSelection.Mode.subtract.title).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(!model.hasMarked)
            .help("Add: mark more. Subtract: take back what's marked. Hold ⌥ to switch for a moment.")
            Button("Remove") { model.removeMarked() }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!model.hasMarked || busy)
                .help("Fill what's marked from what's round it (Return)")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }

    private var busy: Bool { model.selecting || model.filling != nil || model.measuringRemovalMasks }

    /// Add or Subtract: the selection's for an object, the brush's Erase for brushing.
    private var subtracts: Binding<Bool> {
        model.removeMarking == .object ? $model.selectSubtracts : $model.brushErases
    }

    private var hint: String {
        if model.filling != nil { return "Removing…" }
        if model.selecting { return model.selectModelLoaded ? "Selecting…" : "Loading the selection model…" }
        if !model.hasMarked {
            return model.removeMarking == .object ? "Click the thing to remove, paint over it, or circle it" : "Paint over what to remove"
        }
        return "Remove fills what's marked in red"
    }
}

/// The picture and, zoomed in, its sharp area from the full RAW over it (and Before over both,
/// cut off at the split's divider) as Core Animation layers in a view the size of the canvas: a
/// pan moves the layers and the GPU puts them together. As SwiftUI images, every move drew the
/// enlarged picture again. Clicks and drags go through to the canvas.
struct PictureLayers: NSViewRepresentable {
    typealias Detail = (image: CGImage, rect: CGRect)
    let image: CGImage
    let detail: Detail?
    /// Over the picture and its sharp area (`MacEditorPicture.overlay`).
    let overlay: CGImage?
    /// Before, its sharp area, and how much of it shows from the picture's left edge (points).
    let before: (image: CGImage, detail: Detail?, width: CGFloat)?
    /// The picture's place in the canvas (top-left origin).
    let frame: CGRect
    let canvas: CGSize

    func makeNSView(context: Context) -> LayerView { LayerView() }
    func updateNSView(_ view: LayerView, context: Context) { view.show(self) }

    final class LayerView: NSView {
        private let edit = Stack(), overlay = CALayer(), beforeClip = CALayer(), before = Stack()

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            layer?.masksToBounds = true
            beforeClip.masksToBounds = true
            edit.add(to: layer!)
            overlay.contentsGravity = .resize
            overlay.magnificationFilter = .linear
            overlay.minificationFilter = .trilinear
            layer!.addSublayer(overlay)
            layer!.addSublayer(beforeClip)
            before.add(to: beforeClip)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ p: PictureLayers) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Unflipped: y from the bottom.
            let picture = CGRect(x: p.frame.minX, y: p.canvas.height - p.frame.maxY, width: p.frame.width, height: p.frame.height)
            edit.show(p.image, detail: p.detail, in: picture)
            if (overlay.contents as AnyObject?) !== p.overlay { overlay.contents = p.overlay }
            overlay.frame = picture
            overlay.isHidden = p.overlay == nil
            if let b = p.before {
                beforeClip.isHidden = false
                beforeClip.frame = CGRect(x: picture.minX, y: picture.minY, width: min(max(b.width, 0), picture.width), height: picture.height)
                before.show(b.image, detail: b.detail, in: CGRect(origin: .zero, size: picture.size))
            } else {
                beforeClip.isHidden = true
                before.clear()
            }
            CATransaction.commit()
        }
    }

    /// A picture and its sharp area over it.
    final class Stack {
        private let base = CALayer(), sharp = CALayer()

        init() {
            for layer in [base, sharp] {
                layer.contentsGravity = .resize
                layer.magnificationFilter = .linear
                layer.minificationFilter = .trilinear
            }
        }

        func add(to parent: CALayer) {
            parent.addSublayer(base)
            parent.addSublayer(sharp)
        }

        func show(_ image: CGImage, detail: Detail?, in rect: CGRect) {
            if (base.contents as AnyObject?) !== image { base.contents = image }
            base.frame = rect
            if let detail {
                if (sharp.contents as AnyObject?) !== detail.image { sharp.contents = detail.image }
                let r = detail.rect
                sharp.frame = CGRect(x: rect.minX + r.minX * rect.width, y: rect.minY + (1 - r.maxY) * rect.height,
                                     width: r.width * rect.width, height: r.height * rect.height)
                sharp.isHidden = false
            } else {
                sharp.isHidden = true
                sharp.contents = nil
            }
        }

        func clear() {
            base.contents = nil
            sharp.contents = nil
        }
    }
}
