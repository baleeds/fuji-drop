import LightsmithKit
import QuartzCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Full-screen editor for a saved photo: the picture with Auto floating on it, a vectorscope and
/// luma waveform, the Light / Color / Portrait / Masks / Stock / Detail tabs, and Crop and Remove
/// from Tools. Every change saves
/// itself to the variant in the Lightsmith Library (the RAW stays the original).
struct EditorView: View {
    @StateObject private var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("editorScopeView") private var scopeView = EditorScopeView.stored
    /// The Library's actions, opened from the Library: copy, paste and presets on the photo open.
    private let actions: PhoneLibraryActions?

    init(target: EditTarget, name: String, actions: PhoneLibraryActions? = nil, log: @escaping (String) -> Void) {
        _model = StateObject(wrappedValue: EditorModel(target: target, name: name, log: log))
        self.actions = actions
    }

    var body: some View {
        NavigationStack {
            content
                .background(.black)
                .navigationTitle(model.name)  // for VoiceOver; drawn by the principal item so it can fade
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.black, for: .navigationBar)
                .toolbarColorScheme(.dark, for: .navigationBar)
                .toolbar { toolbar }
                // Draw mode has the screen to itself (the picture and the draw bar).
                .toolbar(model.inDrawMode ? .hidden : .visible, for: .navigationBar)
                // While a slider drags, only the picture, the scopes and that slider show.
                .environment(\.activeSlider, model.activeSlider)
        }
        .preferredColorScheme(.dark)
        .task { await model.load() }
        // It saves itself; closing (any way) saves what's left and its preview, and lets the
        // library's background work carry on.
        .onDisappear { Task { [model] in await model.finish() } }
        .modifier(EditorLibraryActions(actions: actions, model: model))
        .autoMissSheet($model.autoMissRequest) { model.writeAutoMiss($0, counted: $1, note: $2) }
        .sheet(isPresented: Binding(get: { model.timingReport != nil }, set: { if !$0 { model.timingReport = nil } })) {
            // A Done button: the scroll view, both ways, takes the swipe that would close it.
            NavigationStack {
                ScrollView([.vertical, .horizontal]) {
                    Text(model.timingReport ?? "")
                        .font(.system(size: 9, design: .monospaced))
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle("Timings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.timingReport = nil } } }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            if let fraction = model.downloadProgress {
                ProgressView(value: fraction) { Text("Getting the original from Google Drive…") }
                    .padding(.horizontal, 40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).tint(.white)
            } else {
                ProgressView(model.makingBacking ? "Reading RAW…" : "Opening RAW…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).tint(.white)
            }
        case .failed(let reason):
            ContentUnavailableView("Can't edit this photo", systemImage: "exclamationmark.triangle", description: Text(reason))
        case .ready:
            GeometryReader { geo in
                // Draw mode (a mask's part drawn, Crop, Remove): the picture and the draw bar alone
                // (one canvas either way, so the picture keeps its zoom going in and out).
                let drawing = model.inDrawMode
                let scopes = scopeView != .off && !drawing
                VStack(spacing: 0) {
                    EditorCanvas(model: model, actions: actions)
                        .frame(maxWidth: .infinity)
                        .frame(height: drawing ? nil : canvasHeight(in: geo.size, scopes: scopes))
                        .frame(maxHeight: drawing ? .infinity : nil)
                    if drawing {
                        DrawBar(model: model)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 4)
                    } else {
                        if scopes {
                            ScopesPanel(model: model, traces: model.scopes, showing: scopeView).frame(height: scopesHeight).padding(.horizontal, 8)
                                .padding(.top, Self.scopesTopPadding)
                        }
                        // Whatever the picture doesn't need goes to the sliders.
                        ToolPanel(model: model)
                            .frame(maxHeight: .infinity)
                            // At the bottom, in reach of a thumb: a floating bar of Liquid Glass,
                            // the sliders scrolling on under it. A bar (not an inset) so the scroll
                            // view fades its content out beneath, and tinted dark, so sliders
                            // passing under don't show through as clutter.
                            .scrollEdgeEffectStyle(.soft, for: .bottom)
                            .safeAreaBar(edge: .bottom, spacing: 0) {
                                ToolBar(model: model)
                                    .frame(height: Self.toolBarHeight)
                                    .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: Capsule())
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 4)
                                    .fadesWhileSliding()
                            }
                    }
                }
                // Measured only while they show (not with them off, or in draw mode).
                .onChange(of: scopes, initial: true) { model.measuresScopes = scopes }
            }
            .overlay(alignment: .top) {
                if let conflict = model.conflict {
                    ConflictBar(conflict: conflict, model: model)
                } else if let message = model.message {
                    // A tap hides it (unless it's work under way); notes and errors also fade on their own.
                    HStack(spacing: 6) {
                        if message.kind == .error { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
                        Text(message.text)
                        if message.kind != .progress { Image(systemName: "xmark").font(.caption2.bold()).foregroundStyle(.secondary) }
                    }
                    .font(.footnote)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .onTapGesture { model.dismissMessage() }
                    .accessibilityAddTraits(message.kind == .progress ? [] : .isButton)
                    .accessibilityHint(message.kind == .progress ? "" : "Hides this message")
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: model.message)
            .animation(.easeInOut(duration: 0.25), value: model.conflict)
        }
    }

    /// The scopes' height: the vectorscope and waveform's, or the histogram's, kept short (a glance).
    private var scopesHeight: CGFloat { scopeView == .histogram ? 72 : 156 }
    private static let scopesTopPadding: CGFloat = 6
    private static let toolBarHeight: CGFloat = 44
    private static let minToolHeight: CGFloat = 260
    /// EditorCanvas's padding on each side.
    private static let canvasPadding: CGFloat = 8

    /// The picture's height at full width, capped so the tools keep at least `minToolHeight`.
    /// A landscape photo leaves the rest of the screen to the sliders instead of letterboxing.
    private func canvasHeight(in size: CGSize, scopes: Bool) -> CGFloat {
        let fixed = (scopes ? scopesHeight + Self.scopesTopPadding : 0) + Self.toolBarHeight
        let available = max(120, size.height - fixed - Self.minToolHeight)
        guard let image = model.preview, image.size.width > 0 else { return available }
        let fitted = (size.width - 2 * Self.canvasPadding) * image.size.height / image.size.width + 2 * Self.canvasPadding
        return min(available, fitted)
    }

    /// The top bar's buttons fade (glass and all) while a slider drags.
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let sliding = model.activeSlider != nil
        // The photo's name, drawn here (over `navigationTitle`) so it can fade too.
        ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
                Text(model.name).font(.headline).lineLimit(1)
                if let variant = model.variantName { Text(variant).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            .fadesWhileSliding()
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.phase == .ready {
                Button {
                    scopeView = scopeView.next
                } label: {
                    Image(systemName: scopeView.symbol)
                }
                .accessibilityLabel(scopeView.accessibilityLabel)
                .accessibilityHint("Switches between the scopes, the histogram and none")
                .fadesWhileSliding()
                Menu {
                    Button("Reset to Original", systemImage: "arrow.counterclockwise") { model.resetAll() }
                    if !model.readOnly {
                        Button("Duplicate as Variant", systemImage: "plus.square.on.square") { model.duplicateAsVariant() }
                            .disabled(model.conflict != nil)
                    }
                    if model.hasChanges {
                        Button("Undo Changes", systemImage: "arrow.uturn.backward") { model.undoChanges() }
                    }
                    // The Library's copy, paste and presets, on this photo (Auto is the Auto button).
                    if let actions, let photo = model.libraryPhoto {
                        Divider()
                        PhoneActionsMenu(actions: actions, keys: [photo.key], shown: photo,
                                         sections: [[.copyEdit, .choosePaste, .pasteEdit], [.applyPreset, .newPreset]], extras: false)
                        EditPresetMenu(presets: actions.presets)
                    }
                    Divider()
                    Button("Mark Auto Miss…", systemImage: "flag") { model.askAutoMiss() }
                        .disabled(!model.canMarkAutoMiss)
                    Button("Report Black Frame", systemImage: "exclamationmark.bubble") { model.reportBlackFrame() }
                    Button(model.regeneratingMasks ? "Regenerating Masks…" : "Regenerate All Masks",
                           systemImage: "arrow.triangle.2.circlepath") { model.regenerateMasks() }
                        .disabled(!model.canRegenerateMasks)
                    Button(model.timingRenders ? "Timing Renders…" : "Time Renders", systemImage: "stopwatch") { model.timeRenders() }
                        .disabled(model.timingRenders)
                    Button("Time Refinements", systemImage: "stopwatch") { model.timeRenders(refinements: true) }
                        .disabled(model.timingRenders)
                    Button("Time Paste Reading", systemImage: "stopwatch") { model.timePasteReading() }
                        .disabled(model.timingRenders)
                    Toggle("Section Tabs", systemImage: "rectangle.split.3x1", isOn: $model.sectionTabs)
                    Picker("Zoomed Preview", systemImage: "plus.magnifyingglass", selection: $model.zoomedPreview) {
                        ForEach(EditorModel.ZoomedPreview.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .fadesWhileSliding()
            }
        }
        .sharedBackgroundVisibility(sliding ? .hidden : .visible)
        ToolbarItem(placement: .confirmationAction) {
            Button { dismiss() } label: { Image(systemName: "checkmark") }
                .accessibilityLabel("Done")
                .fadesWhileSliding()
        }
        .sharedBackgroundVisibility(sliding ? .hidden : .visible)
    }
}

// MARK: Picture

/// The edited picture. Press and hold to see it before this edit; with the dropper armed, a
/// tap sets white balance; in Crop, the crop frame is drawn over the straightened picture.
private struct EditorCanvas: View {
    @ObservedObject var model: EditorModel
    /// The Library's actions, for Presets beside Auto (library photos only).
    let actions: PhoneLibraryActions?
    /// Where the picture is on screen (zoomed and panned), for drawing over it in draw mode:
    /// watched only by the drawing over it (`DrawnOverlay`), so a pan doesn't redo the canvas.
    @State private var imageFrame = ImageFrame()

    var body: some View {
        GeometryReader { geo in
            if let image = model.preview {
                if model.cropping {
                    let fitted = fit(image.size, in: geo.size)
                    ZStack {
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: fitted.width, height: fitted.height)
                        // The picture shows rotated: so does the crop frame.
                        CropOverlay(crop: $model.settings.shownCrop, aspect: model.cropAspect(imageSize: image.size),
                                    fine: model.straightening, dragging: { model.setFrameDragging($0 != nil) })
                            .frame(width: fitted.width, height: fitted.height)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    // Pinch or double-tap to zoom (to about 8 screen pixels per image pixel), drag to pan; tap with the dropper; hold for Before.
                    ZoomableImage(image: image, maxZoom: 40,
                                  onVisibleRect: { model.setVisibleRect($0) },
                                  onTap: { point in
                                      if model.pickingNeutral { model.pickNeutral(at: point) }
                                      else if model.pickingColour { model.pickColour(at: point) }
                                  },
                                  onHold: { model.showingOriginal = $0 },
                                  detail: model.showsEditAsSaved ? model.detail : nil,
                                  overlay: model.overlayImage,
                                  // Reported from UIKit's layout, maybe within this update: set
                                  // after it (as the pager's `onFitted`).
                                  onImageFrame: !model.inDrawMode ? nil : { [imageFrame] frame in
                                      DispatchQueue.main.async { imageFrame.rect = frame }
                                  },
                                  onStroke: strokeHandler(frame: imageFrame),
                                  // Portrait's person: onto their face; All, another tool: back to fit.
                                  focus: model.portraitZoom, fullPixels: model.finishedPixels)
                        .overlay(alignment: .topLeading) {
                            if model.inDrawMode { DrawnOverlay(model: model, frame: imageFrame) }
                        }
                        .clipped()
                        .overlay(alignment: .topLeading) {
                            if model.showingOriginal {
                                Text("Before").font(.footnote.bold())
                                    .floatingPill()
                                    .padding(8)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            // While the dropper is armed, say so on the picture, where the tap goes.
                            if model.pickingNeutral || model.pickingColour {
                                Label(model.pickingNeutral ? "Tap something grey" : "Tap a colour", systemImage: "eyedropper")
                                    .font(.footnote.bold())
                                    .floatingPill()
                                    .padding(8)
                                    .allowsHitTesting(false)
                                    .transition(.opacity)
                            }
                        }
                        .overlay {
                            if model.pickingNeutral || model.pickingColour {
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            } else {
                ProgressView().tint(.white).frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // Auto works across the tools (light, colour, faces, detail), so it floats on the
            // picture it changes, stepping aside while that's being judged.
            if model.showsAutoOnPicture {
                HStack(spacing: 6) {
                    if let actions, let photo = model.libraryPhoto {
                        PresetsButton(actions: actions, photo: photo).disabled(!model.canActOnPicture)
                    }
                    AutoButton(model: model)
                }
                .padding(8)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.showsAutoOnPicture)
        .padding(8)
    }

    /// What one finger on the picture does in draw mode: selects an object, paints a brush, or
    /// (a gradient, or not drawing) nothing (it pans).
    private func strokeHandler(frame: ImageFrame) -> ((StrokePhase) -> Void)? {
        if model.drawnObject != nil { return { selectStroke($0, frame: frame) } }
        if model.drawsBrush { return { stroke($0, frame: frame) } }
        return nil
    }

    /// A finger painting the brush: the stroke, and the brush shown where it is.
    private func stroke(_ phase: StrokePhase, frame: ImageFrame) {
        frame.finger = phase.point
        switch phase {
        case .began(let p): model.beginStroke(at: p)
        case .moved(let p): model.paintStroke(to: p)
        case .ended: model.endStroke()
        case .cancelled: model.cancelStroke()
        }
    }

    /// The stroke's width on screen, points: about a fingertip.
    static let selectWidth: CGFloat = 22

    /// A finger selecting an object: barely moving, a tap (selects what's there); else a stroke
    /// over something or around it, shown while it's painted.
    private func selectStroke(_ phase: StrokePhase, frame: ImageFrame) {
        switch phase {
        case .began(let p): frame.painted = [p]
        case .moved(let p):
            // Points under 2 pt apart add nothing to the stroke, but redraw it.
            let size = frame.rect.size
            if let last = frame.painted.last, hypot((p.x - last.x) * size.width, (p.y - last.y) * size.height) < 2 { return }
            frame.painted.append(p)
        case .cancelled: frame.painted = []
        case .ended:
            let points = frame.painted, size = frame.rect.size
            frame.painted = []
            guard let first = points.first, size.width > 0 else { return }
            let travelled = zip(points, points.dropFirst())
                .reduce(0) { $0 + hypot(($1.1.x - $1.0.x) * size.width, ($1.1.y - $1.0.y) * size.height) }
            if travelled < 10 {
                model.selectTap(at: first)
            } else {
                model.selectStroke(points, width: Self.selectWidth / size.width)
            }
        }
    }

    private func fit(_ image: CGSize, in space: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, space.width > 0, space.height > 0 else { return .zero }
        let s = min(space.width / image.width, space.height / image.height)
        return CGSize(width: image.width * s, height: image.height * s)
    }
}

/// Where the picture is on screen in draw mode (`ZoomableImage.onImageFrame`).
private final class ImageFrame: ObservableObject {
    @Published var rect: CGRect = .zero
    /// The finger painting the brush, normalized in the picture.
    @Published var finger: CGPoint? { didSet { if let finger { lastFinger = finger } } }
    /// Where the finger last painted: the brush rests there, dimmed, between strokes.
    private(set) var lastFinger: CGPoint?
    /// The stroke being painted to select an object, normalized in the picture.
    @Published var painted: [CGPoint] = []
}

/// What's drawn over the picture in draw mode, following its zoom and pan: a gradient's handles,
/// the brush (under the finger, else resting where it last painted), or the stroke
/// selecting an object while it's painted.
private struct DrawnOverlay: View, DrawnOverPicture {
    @ObservedObject var model: EditorModel
    @ObservedObject var frame: ImageFrame

    var settings: EditSettings { model.settings }
    var size: CGSize { model.source?.size ?? .zero }
    var shown: CGSize { frame.rect.size }

    var body: some View {
        let r = frame.rect
        if model.inDrawMode, size.width > 0, r.width > 0 {
            if let drawing = model.drawing, let gradient = model.drawnGradient {
                GradientHandles(gradient: gradient, settings: settings, size: size, shown: shown,
                                change: { model.settings[gradient: drawing.layer, selection: drawing.selection] = $0 },
                                dragging: { model.setDragging($0) })
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
            } else if model.drawnObject != nil, frame.painted.count > 1 {
                Path { $0.addLines(frame.painted.map { CGPoint(x: $0.x * r.width, y: $0.y * r.height) }) }
                    .stroke((model.selectSubtracts ? Color.red : Color.white).opacity(0.55),
                            style: StrokeStyle(lineWidth: EditorCanvas.selectWidth, lineCap: .round, lineJoin: .round))
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
                    .allowsHitTesting(false)
            } else if model.drawsBrush {
                GeometryReader { geo in
                    let (at, resting) = brushCenter(r, in: geo.size)
                    BrushRing(center: at, radius: brushRadius(model.brushSize, at: at), feather: model.brushFeather)
                        .opacity(resting ? 0.55 : 1)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
            }
        }
    }

    /// Where the brush shows, in the picture `r` on screen: under the finger; mid-screen while
    /// its Size or Feather slides; otherwise resting (dimmed) where it last painted, or
    /// mid-screen before the first stroke or once that's panned out of view, so its size shows
    /// before painting.
    private func brushCenter(_ r: CGRect, in view: CGSize) -> (CGPoint, resting: Bool) {
        if let f = frame.finger { return (CGPoint(x: f.x * r.width, y: f.y * r.height), false) }
        let middle = CGPoint(x: view.width / 2 - r.minX, y: view.height / 2 - r.minY)
        if model.dragging { return (middle, false) }
        if let f = frame.lastFinger {
            let p = CGPoint(x: f.x * r.width, y: f.y * r.height)
            let onScreen = CGRect(origin: CGPoint(x: -r.minX, y: -r.minY), size: view)
            if onScreen.contains(p) { return (p, true) }
        }
        return (middle, true)
    }
}

// MARK: Tools

/// The tabs, as icons (Portrait only when the photo has people); the selected one in the accent
/// colour, and a dot on any whose values the edit changes. After a divider, Tools: a sheet with
/// Crop and Remove (a dot when the edit uses either).
private struct ToolBar: View {
    @ObservedObject var model: EditorModel
    @State private var showingTools = false

    var body: some View {
        HStack(spacing: 0) {
            // Portrait stays while it's the tab shown, so it doesn't go from under the finger.
            ForEach(EditorModel.Tool.panels.filter { $0 != .portrait || model.showsPortrait || model.tool == .portrait }) { tool in
                icon(tool.systemImage, label: tool.rawValue, selected: model.tool == tool,
                     adjusted: model.changes.contains(.tool(tool))) { model.tool = tool }
            }
            Divider().frame(height: 22)
            icon("wrench.and.screwdriver", label: "Tools", selected: false,
                 adjusted: EditorModel.Tool.modes.contains { model.changes.contains(.tool($0)) }) { showingTools = true }
                .accessibilityHint("Crop or Remove")
        }
        .padding(.horizontal, 8)
        .animation(.easeInOut(duration: 0.2), value: model.showsPortrait)
        .sheet(isPresented: $showingTools) { ToolsSheet(model: model) }
    }

    private func icon(_ systemImage: String, label: String, selected: Bool, adjusted: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 20))
                .frame(height: 24)
                .editedDot(adjusted, x: 7, y: -2)
                .foregroundStyle(selected ? Color.accentColor : Color.white.opacity(0.85))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(adjusted ? "Edited" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Tools (docs/PORTRAIT-PLAN.md › Crop and Remove as tool modes): a short sheet with the tool
/// modes, a dot on one the edit uses. Picking one starts it in draw mode; its Done or Cancel
/// comes back to the tab.
private struct ToolsSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(EditorModel.Tool.modes) { tool in
                Button {
                    dismiss()
                    model.startTool(tool)
                } label: {
                    Label(tool.rawValue, systemImage: tool.systemImage)
                        .editedDot(model.changes.contains(.tool(tool)))
                        .foregroundStyle(.primary)
                }
                .disabled(tool == .remove && model.readOnly)
            }
            .navigationTitle("Tools")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.height(220)])
    }
}

/// A tool's Reset, at the bottom of its panel: its sliders back to their start (Masks: the
/// selected mask's).
private struct ToolResetButton: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        Button {
            model.resetTool()
        } label: {
            // Named: on Masks it resets only the selected mask, on Color the page shown.
            Label("Reset \(model.resetName)",
                  systemImage: "arrow.counterclockwise")
                .font(.subheadline)
        }
        .buttonStyle(.borderless)
        // Faded mid-drag: no need to work out (on Masks, compare whole edits) on every tick.
        .disabled(!model.dragging && !model.canReset)
        .fadesWhileSliding()
    }
}

private struct ToolPanel: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                switch model.tool {
                case .light:
                    WhiteBalanceControls(model: model)
                    // Tone changes the light reaching the stock (FilmLight).
                    SectionHeader("Exposure")
                    EditSlider(.exposure, model: model)
                    EditSlider(.contrast, model: model)
                    // Their Local share follows their strength (FilmTuning.shadowsLocal(for:)).
                    SectionHeader("Tones")
                    EditSlider(.highlights, model: model)
                    EditSlider(.highlightsArea, model: model)
                    EditSlider(.shadows, model: model)
                    EditSlider(.shadowsArea, model: model)
                    EditSlider(.whites, model: model)
                    EditSlider(.blacks, model: model)
                    SectionHeader("Haze")
                    EditSlider(.dehaze, model: model)
                case .color:
                    ColorControls(model: model)
                case .stock:
                    StockControls(model: model)
                case .masks:
                    MaskControls(model: model)
                case .detail:
                    DetailControls(model: model)
                case .portrait:
                    PortraitControls(model: model)
                case .crop, .remove:
                    // Tool modes: their controls are the draw bar's (`DrawBar`).
                    EmptyView()
                }
                // Not while the masks are being found: there's nothing to reset yet.
                if !(model.tool == .masks && model.masks.isFinding) {
                    ToolResetButton(model: model)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .scrollIndicators(.hidden)
        // A wheel's open window reaches past the panel; everything else has faded meanwhile.
        .scrollClipDisabled(model.activeSlider != nil)
    }
}

/// Auto (`AutoAdjust`), a capsule floating on the picture: sets the photo's light, colour, faces
/// and detail; right after, the same capsule undoes it. While it works, it shows the stage it's
/// at. ⓘ beside it (while Auto's values stand), or a long press any time after, shows what it
/// read and set. Named until first used, then just the wand.
private struct AutoButton: View {
    @ObservedObject var model: EditorModel
    @State private var showingDetails = false

    var body: some View {
        HStack(spacing: 6) {
            Button { model.auto() } label: {
                Group {
                    if model.autoRunning {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(model.autoStage ?? "Auto…").lineLimit(1).contentTransition(.opacity)
                        }
                    } else if model.canUndoAuto {
                        Image(systemName: "arrow.uturn.backward").accessibilityLabel("Undo Auto")
                    } else {
                        Image(systemName: "wand.and.stars").accessibilityLabel("Auto")
                    }
                }
                .pictureCapsule()
            }
            .buttonStyle(.plain)
            .disabled(!model.canActOnPicture)
            // A long press: what the last Auto did, once the capsule no longer offers ⓘ.
            .contextMenu {
                if model.autoReport != nil, !model.autoRunning {
                    Button("What Auto Did", systemImage: "info.circle") { showingDetails = true }
                }
            }
            if model.canUndoAuto, !model.autoRunning {
                Button { showingDetails = true } label: {
                    Image(systemName: "info").font(.subheadline.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Auto details")
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.autoStage)
        .animation(.snappy(duration: 0.25), value: model.canUndoAuto)
        .animation(.snappy(duration: 0.25), value: model.autoRunning)
        .sheet(isPresented: $showingDetails) {
            if let report = model.autoReport { AutoDetailsView(report: report) }
        }
    }
}

/// Presets, a capsule beside Auto on the picture (as the Mac's beside Auto in its panel): a tap
/// lists them, each applying to the photo open; then New Preset from This Photo… and Edit
/// Preset. The banner's Undo takes an apply back.
private struct PresetsButton: View {
    let actions: PhoneLibraryActions
    @ObservedObject private var paste: PasteModel
    @ObservedObject private var presets: PresetsModel
    let photo: VariantRef

    init(actions: PhoneLibraryActions, photo: VariantRef) {
        self.actions = actions
        paste = actions.paste
        presets = actions.presets
        self.photo = photo
    }

    var body: some View {
        Menu {
            let state = actions.state([photo.key], shown: photo)
            Section {
                ForEach(presets.presets) { preset in
                    Button { actions.apply(preset, to: [photo.key], shown: photo) } label: {
                        Text(preset.displayName)
                        Text(preset.groupsLine)
                    }
                }
                .disabled(!PhotoAction.applyPreset.isEnabled(state))
            }
            PhotoActionButton(action: .newPreset, state: state) { actions.perform(.newPreset, [photo.key], shown: photo) }
            EditPresetMenu(presets: presets)
        } label: {
            Image(systemName: "square.stack").pictureCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Presets")
        .accessibilityHint("Applies a preset to this photo, or makes one from it")
    }
}

/// What the last Auto read (the light and content, with confidence), every slider it set (before
/// → after), and why.
private struct AutoDetailsView: View {
    let report: EditorModel.AutoReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Time", value: String(format: "%.1f s", report.seconds))
                    if !report.applied {
                        Text("Not applied: the edit changed while Auto worked.").foregroundStyle(.secondary)
                    }
                }
                if !report.scene.isEmpty {
                    Section("Scene") {
                        ForEach(report.scene, id: \.name) { item in
                            HStack {
                                Text(item.name)
                                Spacer()
                                ProgressView(value: item.weight).frame(width: 80)
                                Text(String(format: "%.0f%%", item.weight * 100))
                                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                            }
                        }
                    }
                }
                ForEach(tools, id: \.self) { tool in
                    Section(tool) {
                        ForEach(report.changes.filter { $0.tool == tool }) { change in
                            HStack {
                                Text(change.name)
                                Spacer()
                                Text(change.before).foregroundStyle(.secondary)
                                Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                                Text(change.after)
                            }
                            .monospacedDigit()
                        }
                    }
                }
                if report.changes.isEmpty { Section { Text("Nothing changed.").foregroundStyle(.secondary) } }
                Section("Why") {
                    ForEach(Array(report.notes.enumerated()), id: \.offset) { _, note in
                        Text(note).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Auto")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    /// The tools with changes, in the order Auto lists them.
    private var tools: [String] {
        report.changes.reduce(into: [String]()) { if !$0.contains($1.tool) { $0.append($1.tool) } }
    }
}

/// A labelled slider, a row to scrub (as on the Mac): the name and value over a thin bar
/// (`SliderTrack`'s colours) with a tick where the value starts and a marker at the value. Drag
/// sideways anywhere on the row: it moves by how far the finger goes, never jumping to the touch
/// (`ScrubDrag`), and a drag that's more up and down scrolls the panel instead (`ScrubSurface`);
/// a press held still a moment takes hold of it first, lit and ready to move.
/// Moving the finger 90 points down from the row while dragging halves its speed. Haptics:
/// a bump on taking hold, clicks as the value changes, a tick at the start value and the ends.
/// −1…1 shown as −100…100 unless a format is given. Double-tap to reset it; dragged near its
/// start value, it holds there with a tick.
private struct EditSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String?
    let defaultValue: Double
    let model: EditorModel
    var display: ((Double) -> String)?
    var track: SliderTrack
    /// Hears the drag start and end.
    var onEditing: ((Bool) -> Void)?
    @Environment(\.sliderTitleAccent) private var titleAccent

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = SliderRange.standard, format: String? = nil,
         defaultValue: Double = 0, model: EditorModel, display: ((Double) -> String)? = nil,
         track: SliderTrack = .plain, onEditing: ((Bool) -> Void)? = nil) {
        self.title = title
        _value = value
        self.range = range
        self.format = format
        self.defaultValue = defaultValue
        self.model = model
        self.display = display
        self.track = track
        self.onEditing = onEditing
    }

    /// One of the edit's whole-frame sliders (`EditControl`): its label, range, start, readout and track from the table.
    init(_ control: EditControl, model: EditorModel, onEditing: ((Bool) -> Void)? = nil) {
        self.init(control.title, value: Binding(get: { control.get(model.settings) }, set: { control.set(&model.settings, $0) }),
                  range: control.range, defaultValue: control.defaultValue(model.settings), model: model, display: control.label,
                  track: control.track, onEditing: onEditing)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(speedName.map { "\(title) · \($0)" } ?? title).font(.subheadline).lineLimit(1)
                    .foregroundStyle(titleAccent ? Color.accentColor : Color.primary)
                Spacer()
                Text(label).font(.subheadline.monospacedDigit()).fontWeight(.medium)
                    .foregroundStyle(atDefault ? .secondary : .primary)
            }
            .frame(height: 30)
            .opacity(editing ? 1 : Self.restingOpacity)
            ScrubBar(value: range.fraction(of: value), anchor: range.fraction(of: defaultValue), track: track, lit: editing)
                .frame(height: 12)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.inset)
        .frame(height: Self.rowHeight)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(editing ? 0.09 : 0)))
        .onGeometryChange(for: CGFloat.self) { $0.size.width - 2 * Self.inset } action: { width = $0 }
        .overlay {
            ScrubSurface(began: {
                editing = true
                drag = ScrubDrag(value: value, x: 0)
                Haptics.grip()
                model.setDragging(id)
                onEditing?(true)
            }, changed: { dx, dy in
                guard var d = drag else { return }
                // Half speed with the finger well down from the row, with a tick going in and out.
                let slower = ScrubDrag.speed(forDistance: dy)
                if slower != d.speed { Haptics.tick() }
                let v = d.value(at: dx, speed: slower, current: value, width: width, range: range)
                if d != drag { drag = d }
                let before = value
                if v != value { snapping.wrappedValue = v }
                // A tick passing the start value without stopping on it (landing on it ticks in
                // `clickIfChanged`), and reaching either end.
                if (before - defaultValue) * (value - defaultValue) < 0 { Haptics.tick() }
                else if value != before, value == range.lowerBound || value == range.upperBound { Haptics.tick() }
            }, ended: {
                guard drag != nil else { return }
                drag = nil
                editing = false
                model.setDragging(nil)
                onEditing?(false)
            }, doubleTapped: resetToDefault)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(label)
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 100
            value = (value + (direction == .increment ? step : -step)).clamped(to: range)
        }
        // Name and value dim at rest, so the picture leads; full while dragged. While
        // another slider drags, this one fades with everything else.
        .animation(.easeOut(duration: 0.15), value: editing)
        .fadesWhileSliding(except: id)
    }

    /// The drag under way: the value it started from and how fast it moves (`ScrubDrag`).
    @State private var drag: ScrubDrag?

    /// The drag's speed when it's slowed, beside the name.
    private var speedName: String? { (drag?.speed ?? 1) < 1 ? "Half Speed" : nil }
    private static let rowHeight: CGFloat = 48, inset: CGFloat = 8


    @State private var editing = false
    /// How bright a slider shows when it isn't being dragged.
    private static let restingOpacity = 0.45
    /// Which slider this is, for fading the others while it drags.
    @State private var id = UUID()

    /// A double-tap: back to the start value, with a tick if that changed anything.
    private func resetToDefault() {
        if !atDefault { Haptics.tick() }
        value = defaultValue
    }

    private var atDefault: Bool { abs(value - defaultValue) < 1e-6 }

    /// The bar's width in points: the whole range's travel, and the detent's measure.
    @State private var width: CGFloat = 0
    /// How close a drag must come to the start value, in points, to hold there.
    private static let detent: CGFloat = 3

    /// Dragged within a few points of the start value, the slider holds there (a detent), so
    /// it's easy to land on exactly; a little further and it moves on, so small values near
    /// it are still in reach.
    private var snapping: Binding<Double> {
        Binding(get: { value }, set: { v in
            let points = abs(v - defaultValue) / (range.upperBound - range.lowerBound) * width
            let wasAtDefault = atDefault
            value = editing && width > 0 && points <= Self.detent ? defaultValue : v
            clickIfChanged(landed: !wasAtDefault && atDefault)
        })
    }

    /// The value shown, and when and where it was, at the drag's last click. A box: written
    /// on every click, it mustn't redraw the slider.
    private final class LastClick {
        var label: String?, value = 0.0, time: CFTimeInterval = 0
    }
    @State private var lastClick = LastClick()

    /// A click each time a drag changes the value shown: faint (20 %) moving slowly, stronger
    /// the faster the drag, up to 60 % at about the whole range a second, as Snapseed does.
    /// Landing on the start value ticks firmer instead.
    private func clickIfChanged(landed: Bool) {
        let last = lastClick
        guard editing else { last.label = nil; return }
        let now = CACurrentMediaTime(), shown = label
        defer { (last.label, last.value, last.time) = (shown, value, now) }
        guard let previous = last.label, shown != previous else { return }
        if landed { return Haptics.tick() }
        let span = range.upperBound - range.lowerBound
        let speed = abs(value - last.value) / span / max(now - last.time, 0.001)
        if !atDefault { Haptics.notch(intensity: 0.2 + 0.4 * min(speed, 1)) }
    }

    private var label: String {
        if let display { return display(value) }
        if let format { return String(format: format, value) }
        return String(Int((value * 100).rounded()))
    }
}

/// The Color tool: a tab for each page (a dot on pages with edits), what a refined stock also
/// adjusts, then the page: Vibrance, Saturation, Density and Soften; the colour editor's
/// ranges (`RangeControls`); the colour wheels with Offset.
private struct ColorControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        TabBar {
            ForEach(ColorPage.allCases) { page in
                PageTab(title: page.rawValue, selected: model.colorPage == page, dot: model.changes.contains(.color(page))) {
                    if page != model.colorPage { Haptics.selection() }
                    model.colorPage = page
                }
            }
        }
        // The stock's own settings are never controls here (docs/STOCK-REFINERY-PLAN.md).
        if let version = EditRenderer.refinedStock(model.settings), case let parts = version.parts, !parts.isEmpty {
            let name = RefinedStocks.shared.name(ofVersion: version.id) ?? "The stock"
            Caption("\(name) also adjusts colour (\(parts.joined(separator: ", "))). This page's settings go on top.")
        }
        switch model.colorPage {
        case .basic:
            SectionHeader("Saturation")
            EditSlider(.vibrance, model: model)
            EditSlider(.saturation, model: model)
            EditSlider(.density, model: model)
            EditSlider(.soften, model: model)
        case .editor:
            RangeControls(model: model)
        case .balance:
            WheelControls(model: model, grading: $model.settings.colorGrading, offset: $model.settings.colorStudio.master)
        }
    }
}

/// The colour wheels (`ColorGrading`): Offset (the whole frame's only, `ColorStudio.master`),
/// Shadows, Midtones and Highlights side by side, each a close-up of the wheel round its tint
/// (`ColorWheel`); then the selected wheel's Hue, Saturation and Luminance as sliders, for a fine
/// tint (Capture One's), and Balance. The whole frame's (the Color tool) or a mask's.
private struct WheelControls: View {
    @ObservedObject var model: EditorModel
    @Binding var grading: ColorGrading
    var offset: Binding<ColorGrading.Wheel>?

    private var choices: [EditorModel.WheelChoice] {
        EditorModel.WheelChoice.allCases.filter { $0 != .offset || offset != nil }
    }

    /// The wheel's binding: `choices` holds Offset only with one.
    private func wheel(_ choice: EditorModel.WheelChoice) -> Binding<ColorGrading.Wheel> {
        choice.range.map { $grading[$0] } ?? offset!
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(choices) { choice in
                ColorWheel(title: choice.rawValue, wheel: wheel(choice), model: model, selected: model.selectedWheel == choice) {
                    model.selectedWheel = choice
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.top, 8)
        let shown = choices.contains(model.selectedWheel) ? model.selectedWheel : .midtones
        let w = wheel(shown)
        SectionHeader(shown.rawValue)
        EditSlider("Hue", value: w.hue, range: 0...360, model: model, display: { "\(Int($0.rounded()) % 360)°" })
        EditSlider("Saturation", value: w.saturation, range: SliderRange.unit, model: model, track: .saturation)
        EditSlider("Luminance", value: w.luminance, model: model)
        SectionHeader("Balance")
        EditSlider("Balance", value: $grading.balance, model: model, display: { v in
            let n = Int((v * 100).rounded())
            return n == 0 ? "0" : String(format: "%+d", n)
        })
        Caption("Press a wheel anywhere and drag to move it under its dot; back to the middle clears it. The wheel you touch (or whose name you tap) gets the sliders above. \(offset != nil ? "Offset tints every tone alike; " : "")Balance moves where shadows end and highlights begin.")
    }
}

/// The colour editor's ranges (`ColorStudio`; the photo's, or a mask's: `EditorModel.studio`): a
/// chip for each, Add and the dropper; then the
/// selected range's Selection strip, as a mask's (which colours it takes: closed, a summary, the
/// eye that shows the range alone, and Edit; open, the hue strip, Width and Falloff), and under it
/// what it does to them.
private struct RangeControls: View {
    @ObservedObject var model: EditorModel

    /// The selected range, bound through `path` (`EditorModel.editStudio`).
    private func range(_ path: WritableKeyPath<EditSettings, ColorStudio>) -> Binding<ColorRange>? {
        guard let id = model.selectedRange, let current = model.settings[keyPath: path][range: id] else { return nil }
        return Binding(get: { model.settings[keyPath: path][range: id] ?? current },
                       set: { model.settings[keyPath: path][range: id] = $0 })
    }

    var body: some View {
        // Whose ranges (the photo's or the mask's), worked out once.
        let path = model.editStudio
        let ranges = model.settings[keyPath: path].ranges
        let range = range(path)
        // No header: the tab over it (a mask's Ranges, the photo's Editor) names it. The gap under
        // the tabs is the wheels' (`WheelControls`).
        ChipRow(scrolls: true) {
            Button {
                Haptics.selection()
                model.pickingColour.toggle()
            } label: {
                Label(model.pickingColour ? "Tap a colour" : "Pick", systemImage: "eyedropper")
            }
            .chipStyle(selected: model.pickingColour)
            ForEach(ranges) { r in
                Button {
                    Haptics.selection()
                    model.selectedRange = r.id
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(Self.swatch(r)).frame(width: 12, height: 12)
                        Text(r.name).editedDot(!r.isNeutral)
                    }
                    .opacity(r.isEnabled ? 1 : 0.5)
                }
                .chipStyle(selected: model.selectedRange == r.id)
                // As the Mac's chips' menu.
                .contextMenu {
                    Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicateRange(r.id) }
                        .disabled(ranges.count >= ColorStudio.maxRanges)
                    Button(r.isEnabled ? "Turn Off" : "Turn On", systemImage: r.isEnabled ? "circle.slash" : "circle") {
                        model.settings[keyPath: path][range: r.id]?.isEnabled.toggle()
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) { model.deleteRange(r.id) }
                }
            }
            Menu {
                ForEach(ColorRange.Preset.allCases) { preset in
                    Button(preset.name) { model.addRange(preset.range) }
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .chipStyle(selected: false)
            .disabled(ranges.count >= ColorStudio.maxRanges)
        }
        .padding(.top, 8)
        if let range {
            let v = range.wrappedValue
            // Which colours it takes, as a mask's Selection strip: the eye shows the range alone.
            VStack(alignment: .leading, spacing: 6) {
                StripHeader(open: model.rangeSelectionOpen) {
                    Text(([ "\(v.name) · ±\(Int(v.width.rounded()))°, fades \(Int(v.falloff.rounded()))°"] + v.bandNotes).joined(separator: " · "))
                        .lineLimit(1).truncationMode(.tail)
                } eye: {
                    IconButton(model.showRange ? "eye.fill" : "eye", on: model.showRange,
                               label: model.showRange ? "Hide Range" : "Show Range") { model.showRange.toggle() }
                } toggle: {
                    model.rangeSelectionOpen.toggle()
                }
                if model.rangeSelectionOpen {
                    HueStrip(range: range, others: ranges.filter { $0.id != v.id }, photoHues: model.photoHues, model: model)
                    EditSlider("Width", value: range.width, range: ColorRange.widthLimits, defaultValue: ColorRange.defaultWidth, model: model,
                               display: { "±\(Int($0.rounded()))°" })
                    EditSlider("Falloff", value: range.falloff, range: ColorRange.falloffLimits, defaultValue: ColorRange.defaultFalloff,
                               model: model, display: { "\(Int($0.rounded()))°" })
                    // As on the Mac: which saturations and lightnesses it takes.
                    EditSlider("Saturation From", value: range.chromaLow, range: ColorRange.chromaLowLimits, model: model,
                               display: { ColorRange.chromaLabel($0, unlimited: $0 <= 1e-4) })
                    EditSlider("Saturation To", value: range.chromaHigh, range: ColorRange.chromaHighLimits, defaultValue: ColorStudio.maxChroma,
                               model: model, display: { ColorRange.chromaLabel($0, unlimited: $0 >= ColorStudio.maxChroma - 1e-4) })
                    EditSlider("Lightness From", value: range.lightLow, range: SliderRange.unit, model: model,
                               display: { ColorRange.lightLabel($0, unlimited: $0 <= 1e-4) })
                    EditSlider("Lightness To", value: range.lightHigh, range: SliderRange.unit, defaultValue: 1, model: model,
                               display: { ColorRange.lightLabel($0, unlimited: $0 >= 1 - 1e-4) })
                    EditSlider("Softness", value: range.softness, range: SliderRange.unit, defaultValue: 0.5, model: model)
                    Caption("The strip shows the colours round \(v.name). Drag the middle mark to move it; the marks above set its width, those below how softly it fades. Grey under the strip: the photo's colours. Saturation and Lightness From and To keep it to some of them (a pumpkin, not the skin beside it); Softness, how gently those limits fade.")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background { SelectionStrip.box(cornerRadius: 10, shown: true) }
            .padding(.top, 4)
            SectionHeader(v.name)
            EditSlider("Hue", value: range.hueShift, model: model, display: { x in
                let d = Int((x * ColorRange.rangeHueDegrees).rounded())
                return d == 0 ? "0°" : String(format: "%+d°", d)
            })
            EditSlider("Saturation", value: range.saturation, model: model, track: .saturation)
            EditSlider("Lightness", value: range.lightness, model: model)
            // Skin is evened by Portrait's Skin Uniformity (as on the Mac).
            if v.name == ColorRange.Preset.skin.name, max(v.hueUniformity, v.saturationUniformity, v.lightnessUniformity) <= 0.001 {
                Caption("To even skin, use Uniformity in Portrait's Skin: it evens each person's skin toward their own tone and keeps its texture.")
            } else {
                SectionHeader("Uniformity")
                EditSlider("Hue", value: range.hueUniformity, range: SliderRange.unit, model: model)
                EditSlider("Saturation", value: range.saturationUniformity, range: SliderRange.unit, model: model)
                EditSlider("Lightness", value: range.lightnessUniformity, range: SliderRange.unit, model: model)
                Caption("Uniformity pulls the range's colours toward the one it was picked from: patchy foliage or a blotchy sky made even.")
            }
            ChipRow {
                Button(v.isEnabled ? "Turn Off" : "Turn On") { range.wrappedValue.isEnabled.toggle() }
                    .chipStyle(selected: false)
                Button("Delete", systemImage: "trash", role: .destructive) { model.deleteRange(v.id) }
                    .chipStyle(selected: false)
            }
        } else if ranges.isEmpty {
            Caption("Pick a colour in the photo, or add one, to make a range. Its Selection dials in which colours it takes; its sliders change their Hue, Saturation and Lightness, and Uniformity evens them out (foliage, sky).")
        } else {
            Caption("Choose a range, pick a colour in the photo, or add one.")
        }
    }

    static func swatch(_ r: ColorRange) -> Color {
        let c = Oklab.displayColor(l: r.targetLightness, c: r.targetChroma, h: r.hue)
        return Color(.sRGB, red: c.x, green: c.y, blue: c.z)
    }
}

/// A colour range's hue strip (its Selection strip, open): Oklab hue left to right round the range
/// (`Window`), the photo's colours as grey below it, the selected range's core (solid lines) and falloff (dashed) over it, other ranges as ticks.
/// Three finger-sized handles: the strip's middle mark moves the range round the hues, the marks
/// above set its width, those below its falloff; each drag is relative to where it pressed.
private struct HueStrip: View {
    @Binding var range: ColorRange
    let others: [ColorRange]
    let photoHues: [Double]
    let model: EditorModel
    /// The range when the drag began.
    @State private var start: ColorRange?
    /// The side a drag widens, when its two marks' handles overlap: the way the finger first went.
    @State private var dragSide: Double?
    @State private var id = UUID()
    private static let handleWidth: CGFloat = 40

    private static let knobRow: CGFloat = 22
    private static let rainbow: CGFloat = 30
    private static let histogram: CGFloat = 18
    private static var height: CGFloat { knobRow + rainbow + histogram + knobRow }

    /// The hues the strip shows: centred on the range, out to past its falloff and at least ±90°
    /// (twice the full circle's room for its marks), the whole circle at most. Held still while a
    /// drag is under way, so the marks move under the finger; centred again after.
    private struct Window {
        let centre: Double, half: Double
        init(_ r: ColorRange) {
            centre = r.hue
            half = min(max(r.width + r.falloff + 25, 90), 180)
        }
        /// Where `hue` is across a strip `w` wide.
        func x(_ hue: Double, _ w: CGFloat) -> CGFloat {
            w / 2 + CGFloat(ColorStudio.hueOffset(hue / 360, centre / 360) * 360 / (2 * half)) * w
        }
        /// The hue change of a finger's `dx` points.
        func degrees(_ dx: CGFloat, _ w: CGFloat) -> Double { Double(dx / max(w, 1)) * 2 * half }
        /// The strip's colours, left to right.
        var gradient: Gradient {
            Gradient(colors: (0...36).map { i in
                let c = Oklab.displayColor(l: 0.72, c: 0.13, h: ColorRange.wrapped(hue: centre - half + 2 * half * Double(i) / 36))
                return Color(.sRGB, red: c.x, green: c.y, blue: c.z)
            })
        }
    }

    var body: some View {
        let view = Window(start ?? range)
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                Rectangle().fill(LinearGradient(gradient: view.gradient, startPoint: .leading, endPoint: .trailing))
                    .frame(width: w, height: Self.rainbow)
                    .offset(y: Self.knobRow)
                Canvas { ctx, size in draw(in: &ctx, width: size.width, view: view) }
                    .allowsHitTesting(false)
                // The width marks (above), the middle (on the strip), the falloff marks (below).
                ForEach([-1.0, 1.0], id: \.self) { side in
                    handle(x: view.x(range.hue + side * range.width, w), y: Self.knobRow / 2, height: Self.knobRow) { dx in
                        guard let s = start, let side = self.side(side, apart: view.x(s.hue + s.width, w) - view.x(s.hue - s.width, w), dx: dx)
                        else { return }
                        range.width = (s.width + side * view.degrees(dx, w)).clamped(to: ColorRange.widthLimits)
                    }
                    handle(x: view.x(range.hue + side * (range.width + range.falloff), w),
                           y: Self.height - Self.knobRow / 2, height: Self.knobRow) { dx in
                        let reach = { (s: ColorRange) in s.width + s.falloff }
                        guard let s = start, let side = self.side(side, apart: view.x(s.hue + reach(s), w) - view.x(s.hue - reach(s), w), dx: dx)
                        else { return }
                        range.falloff = (s.falloff + side * view.degrees(dx, w)).clamped(to: ColorRange.falloffLimits)
                    }
                }
                handle(x: view.x(range.hue, w), y: Self.knobRow + Self.rainbow / 2, height: Self.rainbow) { dx in
                    guard let s = start else { return }
                    range.hue = ColorRange.wrapped(hue: s.hue + view.degrees(dx, w))
                }
            }
            .frame(width: w, height: Self.height)
            .clipped()
        }
        .frame(height: Self.height)
        .padding(.vertical, 4)
        .fadesWhileSliding(except: id)
        .onDisappear { end() }
        .accessibilityElement()
        .accessibilityLabel("\(range.name) hue")
        .accessibilityValue("\(Int(range.hue.rounded())) degrees, width \(Int(range.width.rounded()))")
        .accessibilityAdjustableAction { direction in
            range.hue = ColorRange.wrapped(hue: range.hue + (direction == .increment ? 2 : -2))
        }
    }

    /// A finger-sized handle centred at `x`, `y`; `changed` gets the finger's sideways travel.
    private func handle(x: CGFloat, y: CGFloat, height: CGFloat, changed: @escaping (CGFloat) -> Void) -> some View {
        WheelHandle(onChanged: { t in
            if start == nil {
                start = range
                model.setDragging(id)
                Haptics.selection()
            }
            changed(t.width)
        }, onEnded: end, round: false)
        .frame(width: Self.handleWidth, height: height)
        .position(x: x, y: y)
    }

    private func end() {
        guard start != nil else { return }
        start = nil
        dragSide = nil
        model.setDragging(nil)
    }

    /// Which way a mark moving outward goes (−1 left, +1 right): its own side, or with its pair
    /// `apart` points apart, closer than a handle (one hides the other), the way the finger first
    /// moved, so dragging outward always widens. Nil until the finger has moved.
    private func side(_ own: Double, apart: CGFloat, dx: CGFloat) -> Double? {
        guard apart < Self.handleWidth else { return own }
        if dragSide == nil {
            guard abs(dx) > 2 else { return nil }
            dragSide = dx < 0 ? -1 : 1
        }
        return dragSide
    }

    private func draw(in ctx: inout GraphicsContext, width w: CGFloat, view: Window) {
        let top = Self.knobRow, stripBottom = top + Self.rainbow, histBottom = stripBottom + Self.histogram
        // The photo's colours.
        if !photoHues.isEmpty {
            let n = photoHues.count, binDegrees = 360 / Double(n)
            let bin = CGFloat(binDegrees / (2 * view.half)) * w
            var bars = Path()
            for (i, v) in photoHues.enumerated() where v > 0.005 {
                let xc = view.x((Double(i) + 0.5) * binDegrees, w)
                bars.addRect(CGRect(x: xc - bin / 2, y: stripBottom, width: bin + 0.5, height: max(1, CGFloat(v) * Self.histogram)))
            }
            ctx.fill(bars, with: .color(.primary.opacity(0.35)))
        }
        // Other ranges: a tick at their hue.
        for r in others {
            let xr = view.x(r.hue, w)
            ctx.fill(Path(CGRect(x: xr - 1, y: top, width: 2, height: 7)), with: .color(.white.opacity(r.isEnabled ? 0.9 : 0.4)))
        }
        // The selected range.
        let xm = view.x(range.hue, w)
        let core = CGFloat(range.width / (2 * view.half)) * w, outer = CGFloat((range.width + range.falloff) / (2 * view.half)) * w
        let (c0, c1, o0, o1) = (xm - core, xm + core, xm - outer, xm + outer)
        // Lighter where it takes colours fully.
        ctx.fill(Path(CGRect(x: c0, y: top, width: c1 - c0, height: Self.rainbow)), with: .color(.white.opacity(0.18)))
        for xe in [c0, c1] {
            ctx.fill(Path(CGRect(x: xe - 1, y: 4, width: 2, height: histBottom - 4)), with: .color(.white))
            ctx.fill(Path(ellipseIn: CGRect(x: xe - 5, y: top / 2 - 5, width: 10, height: 10)), with: .color(.white))
        }
        for xe in [o0, o1] {
            var line = Path()
            line.move(to: CGPoint(x: xe, y: top))
            line.addLine(to: CGPoint(x: xe, y: histBottom + Self.knobRow / 2 - 5))
            ctx.stroke(line, with: .color(.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
            ctx.stroke(Path(ellipseIn: CGRect(x: xe - 5, y: histBottom + Self.knobRow / 2 - 5, width: 10, height: 10)),
                       with: .color(.white), lineWidth: 1.5)
        }
        // The middle: a knob in the range's colour.
        let knob = CGRect(x: xm - 8, y: top + Self.rainbow / 2 - 8, width: 16, height: 16)
        ctx.fill(Path(ellipseIn: knob), with: .color(RangeControls.swatch(range)))
        ctx.stroke(Path(ellipseIn: knob), with: .color(.white), lineWidth: 2)
    }
}

/// The colour wheel's picture, `radius` points: hue round it, laid out as the vectorscope
/// (`WheelPaint`), grey at the centre.
private struct WheelArt: View {
    let radius: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(AngularGradient(colors: WheelPaint.hues, center: .center))
            Circle().fill(RadialGradient(colors: [Color(white: 0.55), Color(white: 0.55).opacity(0)],
                                         center: .center, startRadius: 0, endRadius: radius))
            Circle().strokeBorder(Color.primary.opacity(0.35), lineWidth: 1)
        }
        .frame(width: radius * 2, height: radius * 2)
        // One bitmap, so a drag only moves it.
        .drawingGroup()
        // Drawn larger than its window and moved, it reaches far past the clip (which doesn't
        // clip touches) over the wheels beside it: it mustn't take their presses.
        .allowsHitTesting(false)
    }

    /// A tint's place on the wheel, in its radii from the centre (y down).
    static func offset(_ w: ColorGrading.Wheel) -> CGPoint { WheelPaint.offset(w) }

    /// The wheel `radius` points wide, moved so `w`'s tint sits at the centre of a frame.
    static func centred(on w: ColorGrading.Wheel, radius: CGFloat) -> some View {
        let p = offset(w)
        return WheelArt(radius: radius).offset(x: -p.x * radius, y: -p.y * radius)
    }
}

/// The fixed dot over a wheel's centre: the tint it's set to.
private struct WheelDot: View {
    let size: CGFloat

    var body: some View {
        Circle()
            .strokeBorder(Color.white, lineWidth: 2)
            .background(Circle().fill(Color.black.opacity(0.2)))
            .frame(width: size, height: size)
            .shadow(radius: 1)
            .allowsHitTesting(false)
    }
}

/// One colour wheel. At rest, a close-up of the wheel round its tint under a fixed dot; a press
/// anywhere on it takes hold (and makes it the wheel the sliders below adjust). Pressed, the whole wheel opens round
/// the dot, larger than the close-up, and moves with the finger (as a map pans) so the tint under
/// the dot changes: it holds at the centre (no tint) with a tick, like a slider at its start, and
/// stops at the rim. Released, it closes back to the close-up. Its name above, its hue and strength
/// below; while it drags, everything else fades, as for a slider.
private struct ColorWheel: View {
    let title: String
    @Binding var wheel: ColorGrading.Wheel
    let model: EditorModel
    /// Its sliders show (`WheelControls`): its name bright and a white ring round it (neutral, as a
    /// tab: green means something's switched on).
    var selected = false
    /// A tap on its name, or taking hold of it.
    var onSelect: (() -> Void)?
    /// The tint's place (in radii) when the drag began; set while the wheel is open.
    @State private var start: CGPoint?
    /// The tint's hue before VoiceOver took it down to none.
    @State private var lastHue: Double?
    /// Which control this is, for fading the others while it drags.
    @State private var id = UUID()

    /// How much bigger than the circle the wheel is drawn at rest: close enough to see the colours
    /// round the tint, far enough to see which way the rim is.
    private static let zoom: CGFloat = 2.5
    /// The open wheel's radius and the round window it shows in: the wheel larger than the window,
    /// for precision (a point of travel is under 1 % strength), so it shows the part round the tint.
    /// Twice the first size (220 / 320): a point of travel is under half a percent.
    private static let openRadius: CGFloat = 220
    private static let window: CGFloat = 320
    /// The open window's least gap to the screen's sides.
    private static let windowMargin: CGFloat = 8
    /// How near the centre, in points, the tint holds at none.
    private static let detent: CGFloat = 5
    /// The detent in the open wheel's radii.
    private static let detentRadii = detent / openRadius

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.subheadline)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .contentShape(Rectangle())
                .onTapGesture { if !selected { Haptics.selection() }; onSelect?() }
            GeometryReader { geo in
                let r = min(geo.size.width, geo.size.height) / 2
                ZStack {
                    WheelArt.centred(on: wheel, radius: r * Self.zoom)
                    WheelDot(size: 16)
                }
                .frame(width: r * 2, height: r * 2)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(selected ? Color.white.opacity(0.9) : Color.primary.opacity(0.25),
                                               lineWidth: selected ? 2 : 1))
                .overlay {
                    // The handle: the whole wheel (the drag moves it relative to the press, so
                    // where it's pressed doesn't matter).
                    WheelHandle(onChanged: dragged, onEnded: endDrag)
                }
                .overlay {
                    if start != nil {
                        ZStack {
                            WheelArt.centred(on: wheel, radius: Self.openRadius)
                            WheelDot(size: 20)
                        }
                        .frame(width: Self.window, height: Self.window)
                        .background(Color(white: 0.12))
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.3), lineWidth: 1))
                        .shadow(color: .black.opacity(0.5), radius: 10)
                        // Kept on screen: a wheel at the row's end opens inward.
                        .offset(x: Self.inward(geo.frame(in: .global)))
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                    }
                }
                .animation(.spring(duration: 0.25), value: start != nil)
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 96)
            .accessibilityElement()
            .accessibilityLabel("\(title) color wheel")
            .accessibilityValue(wheel.hasTint ? "Hue \(Int(wheel.hue.rounded()) % 360) degrees, strength \(Int((wheel.saturation * 100).rounded()))" : "No tint")
            .accessibilityAdjustableAction { direction in
                // A tint taken down to none isn't stored, hue and all: turned up again, it comes
                // back at the hue it had.
                var w = wheel
                if w.hasTint { lastHue = w.hue } else if let lastHue { w.hue = lastHue }
                w.saturation = min(max(w.saturation + (direction == .increment ? 0.05 : -0.05), 0), 1)
                wheel = w
            }
            Text(wheel.hasTint ? "\(Int(wheel.hue.rounded()) % 360)° · \(Int((wheel.saturation * 100).rounded()))" : "—")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .zIndex(start != nil ? 1 : 0)
        .fadesWhileSliding(except: id)
        .onDisappear { endDrag() }
    }

    /// How far to move the open window, centred on a wheel at `frame`, to keep it on screen.
    private static func inward(_ frame: CGRect) -> CGFloat {
        let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds.width ?? 393
        let half = window / 2, low = windowMargin + half, high = screen - windowMargin - half
        guard low <= high else { return screen / 2 - frame.midX }
        return frame.midX.clamped(to: low...high) - frame.midX
    }

    private func endDrag() {
        guard start != nil else { return }
        start = nil
        model.setDragging(nil)
    }

    /// The finger moved `translation` points from where it pressed the dot.
    private func dragged(_ translation: CGSize) {
        if start == nil {
            // Where the finger's path puts the current tint: past the centre's hold.
            let d = Self.detentRadii
            let p = WheelArt.offset(wheel), s = wheel.saturation
            let k = s > 0.001 ? (d + s * (1 - d)) / s : 0
            start = CGPoint(x: p.x * k, y: p.y * k)
            model.setDragging(id)
            Haptics.selection()
            onSelect?()
        }
        guard let start else { return }
        let r0 = Self.openRadius
        // The wheel follows the finger, so the point under the dot moves the other way.
        var p = CGPoint(x: start.x - translation.width / r0, y: start.y - translation.height / r0)
        var r = hypot(p.x, p.y)
        if r > 1 { p = CGPoint(x: p.x / r, y: p.y / r); r = 1 }
        var w = wheel
        // Held at the centre for the first few points, then from none (no jump to the
        // detent's strength): the wheel stays put a moment, then follows.
        let d = Self.detentRadii
        if r <= d {
            w.saturation = 0
        } else {
            w.saturation = (r - d) / (1 - d)
            w.hue = WheelPaint.hue(at: p)
        }
        // A tick landing on the centre or reaching the rim.
        if wheel.hasTint, !w.hasTint { Haptics.tick() }
        if w.saturation >= 1, wheel.saturation < 1 { Haptics.tick() }
        // Unchanged in the centre's hold: no write, so the editor doesn't redraw for nothing.
        if w != wheel { wheel = w }
    }
}

/// A slider row's touches: a pan that starts only once the finger has moved more sideways than up
/// or down (the scroll view holding it waits for that, then scrolls if it fails), reporting how
/// far it has gone sideways since it started (and up or down); a press held still a moment, which
/// takes hold of it the same way, then follows the finger any way it goes; and a double-tap.
private struct ScrubSurface: UIViewRepresentable {
    let began: () -> Void
    /// How far the finger has gone sideways since the pan began, and up or down from where it pressed.
    let changed: (CGFloat, CGFloat) -> Void
    let ended: () -> Void
    let doubleTapped: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false  // the row is one adjustable element
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        // Held still a moment: taken hold of, then any move drives it (up or down too, for half
        // speed), the panel no longer scrolling.
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.25
        hold.allowableMovement = 8
        hold.delegate = context.coordinator
        view.addGestureRecognizer(hold)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap))
        tap.numberOfTapsRequired = 2
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.surface = self }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var surface: ScrubSurface
        /// The sideways distance already gone when the pan began (its slop), taken off after.
        private var start: CGFloat = 0

        init(_ surface: ScrubSurface) { self.surface = surface }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view)
            switch g.state {
            case .began:
                start = t.x
                surface.began()
            case .changed: surface.changed(t.x - start, t.y)
            case .ended, .cancelled, .failed: surface.ended()
            default: break
            }
        }

        /// Where the held finger pressed, in the surface.
        private var origin: CGPoint = .zero

        @objc func hold(_ g: UILongPressGestureRecognizer) {
            let p = g.location(in: g.view)
            switch g.state {
            case .began:
                origin = p
                surface.began()
            case .changed: surface.changed(p.x - origin.x, p.y - origin.y)
            case .ended, .cancelled, .failed: surface.ended()
            default: break
            }
        }

        @objc func tap() { surface.doubleTapped() }

        /// More sideways than up or down, or it's a scroll.
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let t = pan.translation(in: pan.view)
            if t != .zero { return abs(t.x) > abs(t.y) }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }

        /// The scroll view waits to see whether this is a slide (or a hold) before it scrolls.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            (g is UIPanGestureRecognizer || g is UILongPressGestureRecognizer) && other.view is UIScrollView
        }
    }
}

/// A colour wheel's handle: a UIKit control tracking the finger (as the sliders' `ScrubSurface`
/// tracks in UIKit), rather than a SwiftUI `DragGesture`. A `DragGesture(minimumDistance: 0)` in
/// the tool panel's scroll view left the panel's buttons dead after a drag until the editor was
/// reopened; controls tracked by UIKit never did. Once tracking, the scroll view can't take
/// the touch over (it doesn't cancel a control's touches), so the wheel always closes through
/// `onEnded` (also on a cancelled touch; `ColorWheel.onDisappear` covers the page going).
private struct WheelHandle: UIViewRepresentable {
    /// The finger's offset, in points, from where it pressed (zero on the press itself).
    let onChanged: (CGSize) -> Void
    let onEnded: () -> Void
    /// Takes touches in its circle (a wheel's dot), or its whole frame.
    var round = true

    func makeUIView(context: Context) -> Control {
        let control = Control()
        control.round = round
        control.isExclusiveTouch = true
        control.isAccessibilityElement = false  // the wheel is one adjustable element
        return control
    }

    func updateUIView(_ control: Control, context: Context) {
        control.onChanged = onChanged
        control.onEnded = onEnded
    }

    final class Control: UIControl {
        var onChanged: (CGSize) -> Void = { _ in }
        var onEnded: () -> Void = {}
        var round = true
        /// Where the finger pressed, in window coordinates; set while tracking.
        private var origin: CGPoint?

        /// Round, like the dot (or the whole frame).
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            guard round else { return bounds.contains(point) }
            return hypot(point.x - bounds.midX, point.y - bounds.midY) <= min(bounds.width, bounds.height) / 2
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            origin = touch.location(in: nil)
            onChanged(.zero)
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard let origin else { return false }
            let p = touch.location(in: nil)
            onChanged(CGSize(width: p.x - origin.x, height: p.y - origin.y))
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) { finish() }
        override func cancelTracking(with event: UIEvent?) { finish() }

        private func finish() {
            guard origin != nil else { return }
            origin = nil
            onEnded()
        }
    }
}

/// Temperature and tint as offsets from as shot (temperature on a mired scale, so equal
/// slider steps look like equal colour steps), plus the dropper.
private struct WhiteBalanceControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        if let source = model.source {
            SectionHeader("White Balance", first: true)
            ChipRow {
                Button {
                    Haptics.selection()
                    model.pickingNeutral.toggle()
                } label: {
                    Label(model.pickingNeutral ? "Tap something grey" : "Pick Grey", systemImage: "eyedropper")
                }
                .chipStyle(selected: model.pickingNeutral)
                Button("As Shot") {
                    model.settings.temperature = nil
                    model.settings.tint = nil
                }
                .chipStyle(selected: false)
                .disabled(model.settings.temperature == nil && model.settings.tint == nil)
            }
            EditSlider("Temperature", value: Binding(
                get: { source.temperatureSlider(source.temperature(of: model.settings)) },
                set: { model.settings.temperature = source.storedTemperature(source.temperature(atSlider: $0)) }),
                       model: model, display: { EditRenderer.Source.kelvinLabel(source.temperature(atSlider: $0)) }, track: .temperature)
            EditSlider(EditControls.tint(source), model: model)
        }
    }
}

/// A group title in a tool panel: small caps-style, dimmer and spaced well above the sliders so
/// it doesn't read as another slider's label.
///
/// Every tool's panel is laid out the same way: first, if the tool picks something (a stock, a
/// mask, an aspect), its picker with what goes with the pick (its caption, Intensity, Show
/// Mask); then the sliders, every group under one of these headers (`first` for a tool with no
/// picker, which starts with a header); buttons that act on a group in a `ChipRow` under its
/// header; a group's note in a `Caption` at its end; the tool's Reset last.
private struct SectionHeader: View {
    let title: String
    let first: Bool
    init(_ title: String, first: Bool = false) { (self.title, self.first) = (title, first) }

    var body: some View {
        Text(title.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, first ? 4 : 16)
            .padding(.bottom, 2)
            .fadesWhileSliding()
    }
}

/// A row of chips: buttons under a section header (Pick Grey, As Shot; Rotate, Flip), or with
/// `scrolls`, a tool's picker (masks, aspects) scrolling sideways.
private struct ChipRow<Content: View>: View {
    var scrolls = false
    @ViewBuilder let content: Content

    var body: some View {
        Group {
            if scrolls {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) { content }.padding(.vertical, 4)
                }
                .scrollIndicators(.hidden)
            } else {
                HStack(spacing: 8) {
                    content
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            }
        }
        .fadesWhileSliding()
    }
}

/// Stock (`docs/FILM-PLAN.md`): the first step of an edit. Each stock as a small
/// picture of this photo through it (`EditorModel.stockThumbnails`): Neutral (Standard), Classic,
/// the films, then imported `.cube` tables as custom stocks (Neutral, then the table), and Import
/// LUT. Then the stock's one line, Intensity (mixing with Neutral; none on Neutral) and its effects.
private struct StockControls: View {
    @ObservedObject var model: EditorModel
    @State private var importing = false

    var body: some View {
        let choice = StockChoice(model.settings)
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(StockLibrary.all) { stock in
                    card(stock.name, choice: .stock(stock.id), selected: choice == .stock(stock.id))
                }
                // Refined stocks (made in the Mac's Refinery): chosen on any of their versions;
                // a tap puts the photo on the latest.
                ForEach(model.refinedStocks) { stock in
                    card(stock.displayName, choice: .refined(stock.version), selected: onStock(choice, stock.id))
                }
                ForEach(model.customLooks) { ref in
                    card(ref.name, choice: .custom(ref), selected: choice == .custom(ref))
                        .contextMenu {
                            Button("Remove Stock", systemImage: "trash", role: .destructive) { model.removeLook(ref) }
                        }
                }
                Button { importing = true } label: { tile(systemImage: "plus", title: "Import LUT", selected: false) }
                    .buttonStyle(.plain)
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .fadesWhileSliding()
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data]) { result in
            if case .success(let url) = result { model.importStock(from: url) }
        }
        Caption(caption(choice))
        if choice.intensity != nil {
            EditSlider(.stockIntensity, model: model)
        }
        EffectsControls(model: model)
    }

    private func caption(_ choice: StockChoice) -> String {
        switch choice {
        case .stock(let id):
            return StockLibrary.stock(id)?.header.description ?? "Not on this device: shown as Neutral."
        case .refined(let version):
            guard let made = RefinedStocks.shared.version(version) else {
                return "This refined stock hasn't reached this device yet: shown as Neutral until it does."
            }
            let older = model.refinedStocks.contains { $0.id == made.stock && $0.version != version }
            return "Refined from \(made.baseStock?.name ?? "a stock") in the Refinery on the Mac."
                + (older ? " This photo is on an earlier version: tap the card for the latest." : "")
        case .custom(let ref):
            return model.customLookMissing
                ? "\(ref.name) isn't on this device (removed, or imported on another one): import it again to see it."
                : "Imported LUT, after Neutral. Made for Rec.709 / sRGB pictures; LUTs for log footage will look wrong. Press and hold to remove."
        }
    }

    /// The photo is on one of `stock`'s versions.
    private func onStock(_ choice: StockChoice, _ stock: UUID) -> Bool {
        guard case .refined(let version) = choice else { return false }
        return RefinedStocks.shared.version(version)?.stock == stock
    }

    private func card(_ title: String, choice: StockChoice, selected: Bool) -> some View {
        Button {
            if !selected { Haptics.selection() }
            model.settings = choice.applied(to: model.settings)
        } label: {
            VStack(spacing: 4) {
                Group {
                    if let image = model.stockThumbnails[choice.id] {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Color.gray.opacity(0.25)
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
                label(title, selected: selected)
            }
        }
        .buttonStyle(.plain)
    }

    private func tile(systemImage: String, title: String, selected: Bool) -> some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.18))
                .overlay(Image(systemName: systemImage).font(.title3).foregroundStyle(.secondary))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
                .frame(width: 64, height: 64)
            label(title, selected: selected)
        }
    }

    private func label(_ title: String, selected: Bool) -> some View {
        Text(title).font(.caption).lineLimit(1).frame(width: 72)
            .foregroundStyle(selected ? Color.accentColor : .primary)
    }
}

/// Halation, vignette and grain: the stock's effects.
private struct EffectsControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        SectionHeader("Optics")
        EditSlider(.halation, model: model)
        EditSlider(.vignette, model: model)
        SectionHeader("Grain")
        EditSlider(.grain, model: model)
        EditSlider(.grainSize, model: model)
            .disabled(model.settings.grain <= 0.001)
        Caption("Zoom in to judge grain and halation: like film, they mostly disappear when the whole picture is small.")
    }
}

/// Local adjustments inside masks (docs/MASKS-PLAN.md M3): a chip for each of the edit's masks in
/// the order they were added (not Portrait's person and skin, `listedMaskItems`), then + for a
/// mask found in the photo or drawn. The selected mask's ⋯ renames, inverts, duplicates or deletes
/// it. Scene masks leave people out, so brightening a sky doesn't brighten the person in front of
/// it. Under its Selection strip, its sections as tabs (docs/PORTRAIT-PLAN.md, one slider set for
/// every mask), a dot on those changed, one shown at a time: Light, Color, Detail, Color Tools.
private struct MaskControls: View {
    @ObservedObject var model: EditorModel
    @State private var renaming: MaskItem?

    var body: some View {
        let items = model.settings.listedMaskItems
        let selected = model.selectedItem
        ChipRow(scrolls: true) {
            ForEach(items) { item in
                let isSelected = item.id == selected?.id
                if isSelected, !model.readOnly {
                    // The selected mask's chip: a tap opens its actions (the ⋯ says so).
                    Menu { actions(item) } label: { chip(item, menu: true) }
                        .chipStyle(selected: true)
                } else {
                    // Selected here only on a photo that can't be edited.
                    Button { model.selectMask(item) } label: { chip(item, menu: false) }
                        .chipStyle(selected: isSelected)
                }
            }
            Menu {
                AddRegionItems(regions: model.addableRegions, action: model.addMask)
            } label: {
                Label(items.isEmpty ? "Add Mask" : "Add", systemImage: "plus")
            }
            .chipStyle(selected: false)
            .disabled(model.readOnly)
        }
        .renameMaskAlert($renaming) { model.renameMask($0, to: $1) }
        // Said only when there's no mask to show, or something's wrong with it; the spinner
        // while masks are found or regenerated.
        let note = note(selected), working = model.masks.isFinding || model.regeneratingMasks || model.measuringRemovalMasks
        if note != nil || working {
            HStack(spacing: 8) {
                if working { ProgressView().controlSize(.mini) }
                if let note { Text(note).foregroundStyle(.secondary).lineLimit(2) }
                Spacer(minLength: 4)
            }
            .font(.footnote)
            .padding(.vertical, 4)
            .fadesWhileSliding()
        }
        // The selected mask's Selection strip.
        if let selected {
            if model.isAvailable(selected) {
                SelectionStrip(model: model, item: selected, regions: model.addableRegions)
                    .padding(.vertical, 4)
            }
            let layer = selected.main, region = layer.region
            let sliderSections = region.sliderSections
            let sections = EditorModel.maskSections(of: region), shown = model.shownMaskSection(of: sections)
            let sliders = { (title: String) in sliderSections.first { $0.title == title }?.sliders }
            if !model.sectionTabs {
                // Every section under its header (the ⋯ menu's Section Tabs off).
                ForEach(sections, id: \.self) { section in
                    SectionHeader(section)
                    MaskSectionControls(model: model, layer: layer, sliders: sliders(section))
                        .disabled(!model.isAvailable(selected))
                }
            } else {
            TabBar {
                ForEach(sections, id: \.self) { section in
                    // Its dot: its sliders moved, or Color Tools' ranges or wheels set.
                    let dot = model.isAdjusted(sliders(section).map { .maskSliders(layer.id, $0) } ?? .maskColor(layer.id, nil))
                    PageTab(title: section, selected: section == shown, dot: dot) {
                        if section != shown { Haptics.selection() }
                        model.maskSection = section
                    }
                }
            }
            .padding(.top, 4)
            MaskSectionControls(model: model, layer: layer, sliders: sliders(shown))
                .disabled(!model.isAvailable(selected))
            }
        }
    }

    /// A mask's chip: its icon and title, a dot when it has adjustments; selected, a ⋯ (its
    /// actions open from it).
    private func chip(_ item: MaskItem, menu: Bool) -> some View {
        HStack(spacing: 7) {
            Label(item.title, systemImage: item.systemImage)
            if menu {
                Image(systemName: "ellipsis").font(.footnote.weight(.bold))
            }
        }
        // The dot at the chip's end, past the ⋯ when there is one.
        .editedDot(model.isAdjusted(.mask(item.id)))
        .accessibilityHint(menu ? "Shows the mask's actions" : "")
    }

    /// The selected mask's actions, from its chip.
    @ViewBuilder private func actions(_ item: MaskItem) -> some View {
        Button("Rename…", systemImage: "pencil") { renaming = item }
        Button(item.main.inverted ? "Don't Invert" : "Invert", systemImage: "circle.lefthalf.filled") { model.invertMask(item) }
        Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicateMask(item) }
        // Regenerate is on its found parts (`SelectionStrip`).
        Divider()
        // Red, as a destructive action is, not the chip's accent (which a menu's icons take).
        Button("Delete", systemImage: "trash", role: .destructive) { model.deleteMask(item) }
            .tint(.red)
    }

    /// Said in place of the strip: the masks being found or not found, none picked yet, or the
    /// selected one can't be adjusted (not in this photo, or the scene model failed: Vision's
    /// masks still work then, and the summary says so).
    private func note(_ item: MaskItem?) -> String? {
        switch model.masks {
        case .unknown, .finding: return "Finding masks…"
        case .failed: return "Couldn't find masks"
        case .found(let masks):
            guard let item else {
                return masks.addableRegions.isEmpty ? "No masks found in this photo" : "Add a mask found in this photo"
            }
            return model.isAvailable(item) ? nil : masks.summary(of: item)
        }
    }
}

/// Draw mode's bar (docs/MASKS-PLAN.md, The phone), at the bottom in place of the panel and
/// tools: Crop's or Remove's controls while one's on (`CropBar`, `RemoveBar`); else the mask's
/// part being drawn and the eye, its controls (a radial gradient's Feather), how to draw it,
/// Cancel (back to the edit as it was) and Done.
private struct DrawBar: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.cropping {
                CropBar(model: model)
            } else if model.frameTool == .remove {
                RemoveBar(model: model)
            } else if let drawing = model.drawing, let part = model.drawnSelection {
                HStack(spacing: 8) {
                    Image(systemName: part.region.systemImage).foregroundStyle(.secondary)
                    Text(part.region.title).font(.headline)
                    Spacer(minLength: 4)
                    EyeButton(model: model)
                }
                .fadesWhileSliding()
                switch part.source {
                case .gradient(.radial(let ellipse)):
                    RadialFeatherSlider(model: model, ellipse: ellipse, layer: drawing.layer, selection: drawing.selection)
                    Caption("Drag the middle to move it, the edge handles to size and turn it. Two fingers zoom.")
                case .gradient(.linear):
                    Caption("Drag the ends to set where it's full and where it's gone, the middle to move it. Two fingers zoom.")
                case .brush:
                    HStack(spacing: 4) {
                        Picker("Brush", selection: $model.brushErases) {
                            Text("Paint").tag(false)
                            Text("Erase").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        IconButton("arrow.uturn.backward", label: "Undo Stroke") { model.undoStroke() }
                            .disabled(!model.canUndoStroke)
                        IconButton("arrow.uturn.forward", label: "Redo Stroke") { model.redoStroke() }
                            .disabled(!model.canRedoStroke)
                    }
                    .fadesWhileSliding()
                    BrushSliders(model: model)
                    Caption("One finger paints; two zoom and pan.")
                case .selected(let object):
                    ObjectControls(model: model, object: object)
                case .auto:
                    EmptyView()
                }
                HStack(spacing: 10) {
                    Button("Cancel", role: .cancel) { model.cancelDrawing() }
                        .buttonStyle(.bordered)
                    Spacer(minLength: 0)
                    Button("Done") { model.doneDrawing() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.selecting)
                }
                .fadesWhileSliding()
            }
        }
        .padding(14)
        .background {
            // The tool bar's glass, which it stands in for.
            RoundedRectangle(cornerRadius: 22).fill(.clear)
                .glassEffect(.regular.tint(.black.opacity(0.35)), in: RoundedRectangle(cornerRadius: 22))
                .fadesWhileSliding()
        }
    }
}

/// The draw bar while marking what to remove (docs/REMOVE-PLAN.md): Object or Brush, Add or
/// Subtract (an object's, the brush's Erase), the brush's Size and Feather, what to do next, then
/// Undo (the last removal made here, whole), Remove and Done.
private struct RemoveDrawControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 8) {
            Picker("Mark", selection: $model.removeMarking) {
                ForEach(RemoveMarking.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!EditorModel.canSelectObjects)
            Picker("Taps", selection: subtracts) {
                Text(MaskSelection.Mode.add.title).tag(false)
                Text(MaskSelection.Mode.subtract.title).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!model.hasMarked)
        }
        .fadesWhileSliding()
        if model.removeMarking == .brush { BrushSliders(model: model) }
        DrawHint(model: model, selects: model.removeMarking == .object && model.filling == nil, text: hint)
            .fadesWhileSliding()
        HStack(spacing: 10) {
            IconButton("arrow.uturn.backward", label: "Undo") { model.undo() }
                .disabled(!model.canUndo)
            Spacer(minLength: 0)
            Button("Remove", role: .destructive) { model.removeMarked() }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!model.hasMarked || busy)
            Button("Done") { model.finishTool(keep: true) }
                .buttonStyle(.bordered)
        }
        .fadesWhileSliding()
    }

    /// Selecting, filling, or measuring masks (never alongside a fill on the iPhone).
    private var busy: Bool { model.selecting || model.filling != nil || model.measuringRemovalMasks }

    /// Add or Subtract: the object's, or the brush's Erase.
    private var subtracts: Binding<Bool> {
        model.removeMarking == .object ? $model.selectSubtracts : $model.brushErases
    }

    private var hint: String {
        if model.filling != nil { return "Removing…" }
        if !model.hasMarked {
            return model.removeMarking == .object
                ? "Tap the thing to remove, paint over it, or circle it. Two fingers zoom."
                : "Paint over what to remove. Two fingers zoom."
        }
        return model.selectSubtracts || model.brushErases ? "Tap or paint over what to leave out." : "Remove fills what's red."
    }
}

/// Remove in draw mode (docs/PORTRAIT-PLAN.md › Crop and Remove as tool modes): the removals as
/// chips across the top, ＋ first (marking a new one); under them, marking's controls
/// (`RemoveDrawControls`), or with a removal selected (its area outlined on the picture), its
/// eye (shown or not, to compare), Fill Again, Delete and Done.
private struct RemoveBar: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        let removals = model.settings.removals
        ChipRow(scrolls: true) {
            Button {
                if model.selectedRemoval != nil { Haptics.selection() }
                model.selectedRemoval = nil
            } label: {
                Label("New", systemImage: "plus")
            }
            .chipStyle(selected: model.selectedRemoval == nil)
            .accessibilityHint("Marks something new to remove")
            ForEach(Array(removals.enumerated()), id: \.element.id) { index, removal in
                Button {
                    if model.selectedRemoval != removal.id { Haptics.selection() }
                    model.selectedRemoval = removal.id
                } label: {
                    HStack(spacing: 5) {
                        if model.filling == removal.id { ProgressView().controlSize(.mini) }
                        Label("\(removal.kind.title) \(index + 1)", systemImage: removal.kind.systemImage)
                        if !removal.shown { Image(systemName: "eye.slash").font(.caption).accessibilityLabel("Hidden") }
                    }
                }
                .chipStyle(selected: model.selectedRemoval == removal.id)
            }
        }
        if let removal = removals.first(where: { $0.id == model.selectedRemoval }) {
            Caption("Its area is outlined on the picture. To change it, delete it and mark it again.")
                .fadesWhileSliding()
            HStack(spacing: 10) {
                IconButton(removal.shown ? "eye.fill" : "eye.slash", on: removal.shown,
                           label: removal.shown ? "Hide" : "Show") { model.toggleShown(removal) }
                if model.filling == removal.id {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Fill Again") { model.fillAgain(removal) }
                        .buttonStyle(.bordered)
                        .disabled(model.filling != nil || model.measuringRemovalMasks || model.readOnly)
                }
                Button("Delete", role: .destructive) { model.deleteRemoval(removal) }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(model.readOnly)
                Spacer(minLength: 0)
                Button("Done") { model.finishTool(keep: true) }
                    .buttonStyle(.bordered)
            }
            .fadesWhileSliding()
        } else {
            RemoveDrawControls(model: model)
        }
    }
}

/// The draw bar's controls for selecting an object (the Mac's bar): Add or Subtract, Start Over,
/// and what to do next (or that Vision's working).
private struct ObjectControls: View {
    @ObservedObject var model: EditorModel
    let object: MaskSelected

    var body: some View {
        HStack(spacing: 8) {
            Picker("Taps", selection: $model.selectSubtracts) {
                Text(MaskSelection.Mode.add.title).tag(false)
                Text(MaskSelection.Mode.subtract.title).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(object.isEmpty)
            Button("Start Over") { model.startSelectionOver() }
                .buttonStyle(.bordered)
                .disabled(object.isEmpty || model.selecting)
        }
        DrawHint(model: model, selects: true, text: hint)
    }

    private var hint: String {
        if object.isEmpty { return "Tap the thing to select, paint over it, or circle it. Two fingers zoom." }
        return model.selectSubtracts ? "Tap or paint over what to leave out." : "Tap or paint over more to add it."
    }
}

/// The brush's Size and Feather (a mask's brush, Remove's).
private struct BrushSliders: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        EditSlider("Size", value: $model.brushSize, range: MaskBrush.sizes, defaultValue: MaskBrush.sizeDefault,
                   model: model, display: MaskBrush.sizeText)
        EditSlider("Feather", value: $model.brushFeather, range: 0...1, defaultValue: MaskBrush.featherDefault,
                   model: model, display: wholePercent)
    }
}

/// The draw bar's line on what to do (`text`); when selecting an object, Vision's model's state
/// first while it's being got or couldn't be (with Retry), and "Selecting…" while it works.
private struct DrawHint: View {
    @ObservedObject var model: EditorModel
    let selects: Bool
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            if model.selecting || model.filling != nil || (selects && model.selectModel == .getting) {
                ProgressView().controlSize(.small)
            }
            Caption(selects ? selectState ?? text : text)
            if selects, case .failed = model.selectModel {
                Button("Retry") { model.prepareSelectModel() }.buttonStyle(.bordered).controlSize(.small)
            }
        }
    }

    private var selectState: String? {
        switch model.selectModel {
        case .getting: return "Getting the selection model (the first time, a download)…"
        case .failed(let why): return "Couldn't get the selection model: \(why)"
        case .unknown, .ready: return model.selecting ? "Selecting…" : nil
        }
    }
}

/// A Selection strip's header (a mask's, a colour range's): closed, a summary of the selection,
/// the eye and Edit; open, Selection, the eye and Done. Tapping it opens or closes the strip.
private struct StripHeader<Summary: View, Eye: View>: View {
    let open: Bool
    @ViewBuilder let summary: Summary
    @ViewBuilder let eye: Eye
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: open ? "chevron.down" : "chevron.right")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if open {
                Text("Selection").fontWeight(.semibold)
            } else {
                summary
            }
            Spacer(minLength: 4)
            // Its 32-point target overhangs the line instead of setting its height.
            eye.padding(.vertical, -6)
            Text(open ? "Done" : "Edit").foregroundStyle(Color.accentColor)
        }
        .font(.subheadline)
        .contentShape(Rectangle())
        .onTapGesture {
            Haptics.selection()
            toggle()
        }
        .accessibilityAddTraits(.isButton)
        .fadesWhileSliding()
    }
}

/// The eye: the selected mask shown on the picture or not (the Selection strip's, the draw bar's).
private struct EyeButton: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        IconButton(model.showMask ? "eye.fill" : "eye", on: model.showMask,
                   label: model.showMask ? "Hide Mask" : "Show Mask") { model.showMask.toggle() }
    }
}

/// A small icon button with a finger-sized target: accent when `on`.
/// The eye beside each sharpening slider: the picture as what all sharpening adds
/// (`SharpeningMap`), one switch for all of them. On a RAF on LibRaw only.
private struct SharpeningEye: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        if let url = model.source?.url, LibRawBacking.uses(url) { eye }
    }

    private var eye: some View {
        IconButton(model.showSharpening ? "eye.fill" : "eye", on: model.showSharpening,
                   label: model.showSharpening ? "Show the Photo" : "Show What Sharpening Adds") {
            model.showSharpening.toggle()
        }
    }
}

private struct IconButton: View {
    let systemImage: String
    var on = false
    let label: String
    let action: () -> Void

    init(_ systemImage: String, on: Bool = false, label: String, action: @escaping () -> Void) {
        (self.systemImage, self.on, self.label, self.action) = (systemImage, on, label, action)
    }

    var body: some View {
        Button(action: action) { IconLabel(systemImage: systemImage, on: on) }
            .buttonStyle(.borderless)
            .accessibilityLabel(label)
    }
}

/// `IconButton`'s look, for a menu's label too.
private struct IconLabel: View {
    let systemImage: String
    var on = false

    var body: some View {
        Image(systemName: systemImage)
            .foregroundStyle(on ? Color.accentColor : .secondary)
            .frame(width: 36, height: 32)
            .contentShape(Rectangle())
    }
}

/// A radial gradient's own Feather (the strip's, the draw bar's).
private struct RadialFeatherSlider: View {
    let model: EditorModel
    let ellipse: GradientEllipse
    let layer: UUID
    let selection: UUID

    var body: some View {
        EditSlider("Feather", value: Binding(
            get: { ellipse.feather },
            set: { v in
                var e = ellipse
                e.feather = v
                model.settings[gradient: layer, selection: selection] = .radial(e)
            }), range: 0...1, model: model, display: wholePercent)
    }
}

/// A 0…1 slider as 0…100.
private func wholePercent(_ v: Double) -> String { "\(Int((v * 100).rounded()))" }

/// What a mask or a mask's part can be made from, for the mask chips' Add and the strip's Add and
/// Subtract: the masks found in this photo, and the drawn ones the phone draws (gradients, in draw
/// mode).
private struct AddRegionItems: View {
    let regions: [MaskRegion]
    let action: (MaskRegion) -> Void

    var body: some View {
        Section("Found in This Photo") { RegionButtons(regions: regions, action: action) }
        if EditorModel.canSelectObjects {
            Section { Button("Select Object", systemImage: MaskRegion.selected.systemImage) { action(.selected) } }
        }
        Section("Draw") { RegionButtons(regions: EditorModel.drawnRegions, action: action) }
    }
}

/// A menu's buttons, one per region (its title and icon).
private struct RegionButtons: View {
    let regions: [MaskRegion]
    let action: (MaskRegion) -> Void

    var body: some View {
        ForEach(regions, id: \.self) { region in
            Button(region.title, systemImage: region.systemImage) { action(region) }
        }
    }
}

/// The selected mask's Selection strip (docs/MASKS-PLAN.md, Masks panel; the Mac's alike): closed,
/// one line summing up what it's made of ("Sky − Person", a dot when a part's edge is changed),
/// the eye that shows it on the picture, and Edit. Open (`EditorModel.selectionOpen`, the mask
/// shown meanwhile): its parts, its own first then each one added or subtracted, the tapped one
/// with its controls under it, then Add and Subtract (masks found in this photo, gradients). A
/// gradient's or brush's Draw, and an object's Select Again, open draw mode.
private struct SelectionStrip: View {
    @ObservedObject var model: EditorModel
    let item: MaskItem
    /// What Add and Subtract offer: the masks found in this photo (`EditorModel.addableRegions`).
    let regions: [MaskRegion]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header
            if model.selectionOpen { parts }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background { Self.box(cornerRadius: 10, shown: true) }
    }

    /// A rounded box behind the strip or a part, fading while a slider drags (a slider in it
    /// stays, `EditSlider`). A colour range's strip too.
    fileprivate static func box(cornerRadius: CGFloat, shown: Bool) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius).fill(Color.white.opacity(shown ? 0.06 : 0)).fadesWhileSliding()
    }

    /// Closed: what it's made of, the eye, Edit; open: Selection, the eye, Done. Tapping it opens
    /// or closes it.
    private var header: some View {
        StripHeader(open: model.selectionOpen) {
            Text(summary).lineLimit(1).truncationMode(.middle)
            if item.main.selections.contains(where: \.edgeChanged) { Self.edgeDot }
        } eye: {
            EyeButton(model: model)
        } toggle: {
            model.selectionOpen.toggle()
        }
    }

    @ViewBuilder private var parts: some View {
        let selections = item.main.selections
        let picked = model.edgeSelection(of: item)
        ForEach(selections) { selection in
            part(selection, first: selection.id == selections[0].id, picked: selection.id == picked.id,
                 combined: selections.count > 1)
        }
        if !model.readOnly {
            HStack(spacing: 8) {
                ForEach([MaskSelection.Mode.add, .subtract], id: \.self) { mode in
                    Menu {
                        AddRegionItems(regions: regions) { model.addSelection($0, mode: mode, to: item) }
                    } label: {
                        Label(mode.title, systemImage: mode == .add ? "plus" : "minus")
                    }
                    .chipStyle(selected: false)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
            .fadesWhileSliding()
        }
    }

    /// A part's line (+ / −, its icon and title, the edge dot, Invert, ✕ but for the first), and
    /// when it's picked (or the only one), its controls under it. Tapping the line picks it; a
    /// long press switches it between added and subtracted.
    @ViewBuilder private func part(_ selection: MaskSelection, first: Bool, picked: Bool, combined: Bool) -> some View {
        let highlighted = picked && combined
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                // The mask's own part starts the line; those after it, their + / − first.
                if !first { Image(systemName: selection.mode.systemImage).foregroundStyle(.secondary) }
                Image(systemName: selection.region.systemImage).foregroundStyle(.secondary)
                Text(selection.title).lineLimit(1).fontWeight(highlighted ? .semibold : .regular)
                // Inverted (from its menu): said after its name.
                if selection.inverted {
                    Image(systemName: "circle.lefthalf.filled").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Inverted")
                }
                if selection.edgeChanged { Self.edgeDot }
                Spacer(minLength: 4)
                if !model.readOnly {
                    Menu { MaskPartActions(model: model, selection: selection, item: item, first: first) } label: {
                        IconLabel(systemImage: "ellipsis.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(selection.title) Actions")
                    // Overhangs the line a little, as the header's eye does.
                    .padding(.vertical, -4)
                }
            }
            .font(.subheadline)
            .contentShape(Rectangle())
            .onTapGesture {
                if !picked { Haptics.selection() }
                model.selectedSelection = selection.id
            }
            .contextMenu { if !model.readOnly { MaskPartActions(model: model, selection: selection, item: item, first: first) } }
            .fadesWhileSliding()
            if picked { controls(selection) }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background { Self.box(cornerRadius: 8, shown: highlighted) }
    }

    /// A part's own controls: its edge (Choke, Feather); a gradient's Draw (and a radial one's
    /// Feather); a brush's Draw; an object's edge and Select Again.
    @ViewBuilder private func controls(_ selection: MaskSelection) -> some View {
        switch selection.source {
        case .gradient(let gradient):
            if case .radial(let ellipse) = gradient {
                RadialFeatherSlider(model: model, ellipse: ellipse, layer: item.id, selection: selection.id)
            }
            drawButton(selection)
        case .brush:
            drawButton(selection)
        case .auto, .selected:
            EditSlider("Choke", value: $model.settings[steps: item.id, selection: selection.id].choke, model: model)
            EditSlider("Feather", value: $model.settings[steps: item.id, selection: selection.id].feather,
                       range: 0...1, model: model, display: wholePercent)
            if selection.selected != nil, EditorModel.canSelectObjects {
                Button("Select Again", systemImage: MaskRegion.selected.systemImage) { model.draw(selection, in: item) }
                    .chipStyle(selected: false)
                    .disabled(model.readOnly || model.matting)
                    .fadesWhileSliding()
            }
        }
    }

    /// Draw mode for a gradient (its handles over the picture) or a brush (painting).
    private func drawButton(_ selection: MaskSelection) -> some View {
        Button("Draw", systemImage: "hand.draw") { model.draw(selection, in: item) }
            .chipStyle(selected: false)
            .disabled(model.readOnly)
            .fadesWhileSliding()
    }

    /// What it's made of, in a line: "Sky − Person".
    private var summary: String { item.selectionSummary }

    private static var edgeDot: some View {
        Circle().fill(Color.yellow).frame(width: 6, height: 6).accessibilityLabel("Edge changed")
    }
}

/// The selected mask's section shown: its sliders (a section of `MaskRegion.sliderSections`,
/// shared by both editors), or (nil) Color Tools: tabs for its own ranges (the colour editor's,
/// inside the mask, `RangeControls`) and its wheels with Offset (a dot on those with edits).
private struct MaskSectionControls: View {
    @ObservedObject var model: EditorModel
    let layer: Mask
    let sliders: [MaskSlider]?

    var body: some View {
        if let sliders {
            Spacer().frame(height: 6)
            ForEach(sliders, id: \.self) { kind in
                MaskSliderRow(model: model, kind: kind, region: layer.region, value: $model.settings[layer: layer.id][dynamicMember: kind.keyPath])
            }
        } else {
            let adjustments = $model.settings[layer: layer.id]
            TabBar {
                ForEach(MaskColorPage.allCases) { page in
                    PageTab(title: page.rawValue, selected: model.maskColorPage == page, dot: model.isAdjusted(.maskColor(layer.id, page))) {
                        if page != model.maskColorPage { Haptics.selection() }
                        model.maskColorPage = page
                    }
                }
            }
            .padding(.top, 8)
            switch model.maskColorPage {
            case .ranges: RangeControls(model: model)
            case .wheels: WheelControls(model: model, grading: adjustments.colorGrading, offset: adjustments.colorStudio.master)
            }
        }
    }
}

/// One mask slider: a layer's, or Portrait's Person's or Skin's (`title` in place of its own name).
private struct MaskSliderRow: View {
    @ObservedObject var model: EditorModel
    let kind: MaskSlider
    let region: MaskRegion
    let value: Binding<Double>
    var title: String?
    /// Where a double tap puts it back: a Portrait person's is All's value.
    var defaultValue: Double = 0

    var body: some View {
        let name = title ?? kind.title
        switch kind {
        case .exposure:
            EditSlider(name, value: value, range: region.exposureRange, format: "%+.2f EV", defaultValue: defaultValue, model: model)
        case .sharpening:
            HStack(spacing: 8) {
                EditSlider(name, value: value, model: model)
                SharpeningEye(model: model)
            }
        case .temperature:
            EditSlider(name, value: value, defaultValue: defaultValue, model: model, display: { v in
                model.source?.regionTemperatureLabel(slider: v, edit: model.settings.temperature) ?? EditRenderer.Source.tintLabel(v)
            }, track: kind.track)
        case .tint: EditSlider(name, value: value, defaultValue: defaultValue, model: model, display: EditRenderer.Source.tintLabel, track: kind.track)
        case .uniformity: EditSlider(name, value: value, range: 0...1, defaultValue: defaultValue, model: model, display: wholePercent)
        default: EditSlider(name, value: value, defaultValue: defaultValue, model: model, track: kind.track)
        }
    }
}

/// Portrait (docs/PORTRAIT-PLAN.md): everyone in the photo at once, or one person
/// (docs/PER-PERSON-PLAN.md). The strip of faces (All, then each face) and the eye that shows what
/// was found; then its sections as tabs (`PortraitSection`, a dot on those changed, or with a
/// person selected, on those with their own values), one shown at a time. Person and Skin are the
/// person and skin layers (moving one adds them); Face, Eyes, Mouth and Hair are Face Enhance, on
/// each face. A person's sliders start at All's values, and a double tap goes back to them.
private struct PortraitControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        let people = model.portraitHasPeople, faces = model.portraitHasFaces
        let shown = model.portraitFaces
        let person = model.portraitSelected(in: shown)?.key
        HStack(spacing: 8) {
            if model.masks.isFinding {
                findingPeople
            } else if model.masks.masks != nil, !people, !faces {
                Text("No people found in this photo.").foregroundStyle(.secondary)
            } else if model.masks.masks != nil {
                if shown.isEmpty {
                    // Faces with no one's share of the people to tell: All alone.
                    Text(faces ? "Everyone" : "No faces").foregroundStyle(.secondary)
                } else {
                    PortraitStrip(picture: model.preview?.cgImage, hold: !model.showsEditAsSaved || model.dragging, faces: shown,
                                  selected: model.portraitPerson, select: { i in
                                      if i != model.portraitPerson { Haptics.selection() }
                                      model.portraitPerson = i
                                  }, reset: { model.resetPortraitPerson($0) }, side: 48)
                        .equatable()
                }
                Spacer(minLength: 4)
                IconButton(model.showPortrait ? "eye.fill" : "eye", on: model.showPortrait,
                           label: model.showPortrait ? "Hide What Was Found" : "Show What Was Found") { model.showPortrait.toggle() }
            }
            Spacer(minLength: 0)
        }
        .font(.subheadline)
        .frame(minHeight: 32)
        .fadesWhileSliding()
        if person != nil, !model.portraitSplitReady {
            HStack(spacing: 8) { findingPeople }.font(.footnote)
        }
        // A person's sliders wait for their share of the people.
        let ready = person == nil || model.portraitSplitReady
        if !model.sectionTabs {
            // Every section under its header (the ⋯ menu's Section Tabs off).
            ForEach(PortraitSection.allCases) { section in
                SectionHeader(section.rawValue)
                sliders(section, person: person, enabled: (section.isPeople ? people : faces) && ready)
            }
        } else {
            TabBar {
                ForEach(PortraitSection.allCases) { section in
                    let dot = model.isAdjusted(section.scope(person: person))
                    PageTab(title: section.rawValue, selected: model.portraitSection == section, dot: dot) {
                        if section != model.portraitSection { Haptics.selection() }
                        model.portraitSection = section
                    }
                }
            }
            let section = model.portraitSection
            Spacer().frame(height: 6)
            sliders(section, person: person, enabled: (section.isPeople ? people : faces) && ready)
        }
    }

    /// A section's sliders, disabled without what they act on.
    private func sliders(_ section: PortraitSection, person: FaceKey?, enabled: Bool) -> some View {
        ForEach(section.sliders(in: model.settings, person: person), id: \.self) { slider($0, person: person) }
            .disabled(!enabled)
    }

    private var findingPeople: some View {
        Group {
            ProgressView().controlSize(.mini)
            Text("Finding people…").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func slider(_ slider: PortraitSection.Slider, person: FaceKey?) -> some View {
        // A person's double tap goes back to All's value.
        let v = slider.value(in: $model.settings, person: person)
        Group {
            switch slider {
            case let .layer(region, kind, title):
                MaskSliderRow(model: model, kind: kind, region: region, value: v.value, title: title, defaultValue: v.default)
            case .face:
                EditSlider(slider.faceTitle ?? "", value: v.value, range: SliderRange.unit, defaultValue: v.default, model: model, display: wholePercent)
            }
        }
        .environment(\.sliderTitleAccent, PortraitSection.scope(slider, person: person).map(model.isAdjusted) ?? false)
    }
}

/// The Detail tool: Texture, Clarity and Sharpening on the whole frame (`EditDetail.swift`;
/// each mask has its own), Lens Blur (`LensBlur`; each mask adds to it), then noise reduction and RAW sharpening (RAFs, starting from
/// values tuned for the ISO): ours on an X-Trans RAF (LibRaw), else Apple's.
private struct DetailControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        Group {
            SectionHeader("Structure", first: true)
            EditSlider(.texture, model: model)
            EditSlider(.clarity, model: model)
            HStack(spacing: 8) {
                EditSlider(.sharpening, model: model)
                SharpeningEye(model: model)
            }
            SectionHeader("Lens")
            // The lens's own shading and distortion taken out: each only for a lens with a profile of it.
            ForEach([EditControl.lensShading, .lensDistortion], id: \.name) { control in
                if EditControls.isAvailable(control, settings: model.settings) { EditSlider(control, model: model) }
            }
            HStack(spacing: 8) {
                EditSlider(.lensBlur, model: model)
                IconButton(model.showBlurMap ? "eye.fill" : "eye", on: model.showBlurMap,
                           label: model.showBlurMap ? "Hide Blur Map" : "Show Blur Map") { model.showBlurMap.toggle() }
            }
            SectionHeader("Noise")
            if let tuned = model.tunedNoise {
                slider("Noise Reduction", \.luminance, tuned)
                slider("Color Noise", \.color, tuned)
                // On LibRaw, RAW Sharpening is our capture sharpener, with Capture One's other
                // three controls and an eye showing what it adds (as on the Mac).
                if let url = model.source?.url, LibRawBacking.uses(url) {
                    HStack(spacing: 8) {
                        slider("RAW Sharpening", \.sharpness, tuned)
                        SharpeningEye(model: model)
                    }
                    slider("Radius", \.radius, tuned, range: 0.3...2, format: "%.1f px")
                    slider("Threshold", \.threshold, tuned, range: 0...10, format: "%.1f")
                    slider("Halo Suppression", \.halo, tuned)
                } else {
                    slider("RAW Sharpening", \.sharpness, tuned)
                }
                Caption(caption)
            } else {
                Caption("This RAW is a DNG: Core Image has no noise reduction or sharpening for it. A merged photo's noise was already averaged out by Merge.")
            }
        }
    }

    private var caption: String {
        let iso = model.source?.iso.map { "ISO \(Int($0))" } ?? "this ISO"
        return "Starts tuned for \(iso). Texture and Sharpening hold back on noisy frames. Zoom in to judge: the full picture is too small to show noise."
    }

    private func slider(_ title: String, _ path: WritableKeyPath<EditSettings.Noise, Double>,
                        _ tuned: EditSettings.Noise, range: ClosedRange<Double> = 0...1, format: String? = nil) -> some View {
        EditSlider(title, value: Binding(
            get: { (model.settings.noise ?? tuned)[keyPath: path] },
            set: {
                var n = model.settings.noise ?? tuned
                n[keyPath: path] = $0
                model.settings.noise = n
            }), range: range, format: format, defaultValue: tuned[keyPath: path], model: model)
    }
}

/// Crop in draw mode (docs/PORTRAIT-PLAN.md › Crop and Remove as tool modes; the frame over the
/// whole picture, `EditorCanvas`): the aspects, Straighten, Vertical and Horizontal, then Cancel
/// (the crop and rotation as they were), Rotate, Flip, Reset and Done.
private struct CropBar: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ChipRow(scrolls: true) {
            ForEach(CropAspect.allCases) { aspect in
                Button(aspect.label) { model.setAspect(aspect) }
                    .chipStyle(selected: model.aspect == aspect)
            }
            if model.aspect.ratio != nil, model.aspect != .square {
                Button {
                    Haptics.selection()
                    model.cropPortrait.toggle()
                    model.setAspect(model.aspect)
                } label: {
                    Image(systemName: "rectangle.portrait.rotate")
                }
                .chipStyle(selected: false)
                .accessibilityLabel("Swap crop orientation")
            }
        }
        // As the picture shows: the same drag turns it the same way, flipped or not.
        // A fine grid over the picture while any of these drags (`CropGrid`).
        EditSlider(.straighten, model: model, onEditing: { model.straightening = $0 })
        EditSlider(.vertical, model: model, onEditing: { model.straightening = $0 })
        EditSlider(.horizontal, model: model, onEditing: { model.straightening = $0 })
        HStack(spacing: 4) {
            Button("Cancel", role: .cancel) { model.finishTool(keep: false) }
                .buttonStyle(.bordered)
            Spacer(minLength: 0)
            IconButton("rotate.left", label: "Rotate left") { model.rotateLeft() }
            IconButton("arrow.left.and.right.righttriangle.left.righttriangle.right", label: "Flip horizontally") { model.mirror() }
            IconButton("arrow.counterclockwise", label: "Reset Crop") { model.resetTool() }
                // Faded mid-drag: not worked out on every tick.
                .disabled(!model.dragging && !model.canReset)
            Spacer(minLength: 0)
            Button("Done") { model.finishTool(keep: true) }
                .buttonStyle(.borderedProminent)
        }
        .fadesWhileSliding()
    }
}

extension FaceParts.Part {
    var label: String {
        switch self {
        case .skin: return "skin"
        case .eyeWhites: return "eye whites"
        case .iris: return "iris"
        case .lips: return "lips"
        case .teeth: return "teeth"
        case .hair: return "hair"
        case .brows: return "brows"
        case .accessories: return "accessories"
        }
    }
}

/// The editor's chips: bordered, accent when selected.
private extension View {
    func chipStyle(selected: Bool) -> some View {
        buttonStyle(.bordered).tint(selected ? .accentColor : .gray).font(.subheadline)
    }
}

/// Tabs: which page shows, not a setting. Segments in one recessed track, the shown one raised in
/// neutral grey, so they never read as a chip that's switched on (green, `chipStyle`). As the Mac's.
private struct TabBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.black.opacity(0.32)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
            .fadesWhileSliding()
    }
}

/// One tab in a `TabBar`, at least 36 points tall: a dot when its page is changed from a new edit.
private struct PageTab: View {
    let title: String
    let selected: Bool
    var dot = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
                if dot { Circle().fill(Color.accentColor).frame(width: 6, height: 6) }
            }
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.16))
                        .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(dot ? "Edited" : "")
    }
}

/// Small secondary text under a tool's controls.
private struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
            .fadesWhileSliding()
    }
}

extension EnvironmentValues {
    /// A slider is being dragged: everything but the picture and that slider fades.
    /// The slider being dragged (`EditorModel.activeSlider`): everything else fades.
    @Entry var activeSlider: UUID? = nil
}

/// A control that sets `activeSlider` must track its drag in UIKit (`ScrubSurface`, `WheelHandle`), not
/// with a SwiftUI `DragGesture`: the wheel's did, and after a drag the tool panel's buttons
/// stopped answering until the editor was reopened.
private struct FadesWhileSliding: ViewModifier {
    /// The slider that stays (itself, on a slider).
    let except: UUID?
    @Environment(\.activeSlider) private var activeSlider

    func body(content: Content) -> some View {
        let hidden = activeSlider != nil && activeSlider != except
        content
            .opacity(hidden ? 0 : 1)
            .allowsHitTesting(!hidden)
            .animation(.easeInOut(duration: 0.2), value: hidden)
    }
}

private extension View {
    /// Fades out while a slider (other than `except`) drags (`EnvironmentValues.activeSlider`).
    func fadesWhileSliding(except: UUID? = nil) -> some View { modifier(FadesWhileSliding(except: except)) }

    /// A label floating on the picture ("Before", "Tap something grey").
    func floatingPill() -> some View {
        padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
    }

    /// A button floating on the picture (Auto, Presets): a material capsule.
    func pictureCapsule() -> some View {
        font(.subheadline.weight(.medium))
            .padding(.horizontal, 12).frame(minWidth: 40, minHeight: 36)
            .background(.ultraThinMaterial, in: Capsule())
            .contentShape(Capsule())
    }
}

/// "Changed on MacBook · Load theirs · Keep mine", or, deleted there, "Keep as new variant":
/// the variant open here changed on another device. Autosave waits for the answer.
private struct ConflictBar: View {
    let conflict: EditorModel.Conflict
    @ObservedObject var model: EditorModel

    var body: some View {
        HStack(spacing: 10) {
            switch conflict {
            case .changed(let device, _, _):
                Text("Changed on \(device)").lineLimit(1)
                Spacer(minLength: 4)
                Button("Load theirs", action: model.loadTheirs)
                Button("Keep mine", action: model.keepMine).fontWeight(.semibold)
            case .pasted:
                Text("Pasted while you edited").lineLimit(1)
                Spacer(minLength: 4)
                Button("Load Paste", action: model.loadTheirs)
                Button("Keep mine", action: model.keepMine).fontWeight(.semibold)
            case .deleted:
                Text("Deleted on another device").lineLimit(1)
                Spacer(minLength: 4)
                Button("Keep as New Variant", action: model.keepAsNewVariant).fontWeight(.semibold)
            }
        }
        .font(.footnote)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .transition(.opacity)
    }
}

/// The Library's actions inside the editor, opened from the Library: their sheets and banner
/// here (the editor covers the Library's), and the editor as the photo copy and paste reach.
private struct EditorLibraryActions: ViewModifier {
    let actions: PhoneLibraryActions?
    let model: EditorModel

    func body(content: Content) -> some View {
        if let actions {
            content
                .phoneLibraryActions(actions, inEditor: true)
                .onAppear { actions.paste.editor = model }
                .onDisappear { if actions.paste.editor === model { actions.paste.editor = nil } }
        } else {
            content
        }
    }
}

/// A photo to open in the editor (from the import viewer or the Library viewer).
struct EditorLaunch: Identifiable {
    let target: EditTarget
    let name: String
    var id: EditTarget { target }
}

extension View {
    /// The editor, full screen, for `item` while it's set.
    func photoEditor(item: Binding<EditorLaunch?>, log: @escaping (String) -> Void) -> some View {
        fullScreenCover(item: item) { launch in
            EditorView(target: launch.target, name: launch.name, log: log)
        }
    }
}

extension View {
    /// The accent dot at the top right that marks something with edits (a tool, a page, a mask,
    /// a range).
    func editedDot(_ shown: Bool, x: CGFloat = 6, y: CGFloat = -4) -> some View {
        overlay(alignment: .topTrailing) {
            if shown { Circle().fill(Color.accentColor).frame(width: 6, height: 6).offset(x: x, y: y) }
        }
    }
}
