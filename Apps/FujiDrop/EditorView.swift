import FujiDropKit
import SwiftUI

/// Full-screen editor for a saved photo: the picture, a vectorscope and luma waveform, and the
/// Light / Color / Crop tools. Saving renders the full-size photo and stores it as a Photos
/// edit (the RAW stays the original; Photos' Revert undoes it).
struct EditorView: View {
    @StateObject private var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("editorShowsScopes") private var showScopes = true
    @State private var confirmDiscard = false
    @State private var confirmRevert = false

    init(assetID: String, name: String, reference: URL?, log: @escaping (String) -> Void) {
        _model = StateObject(wrappedValue: EditorModel(assetID: assetID, name: name, reference: reference, log: log))
    }

    var body: some View {
        NavigationStack {
            content
                .background(.black)
                .navigationTitle(model.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.black, for: .navigationBar)
                .toolbarColorScheme(.dark, for: .navigationBar)
                .toolbar { toolbar }
        }
        .preferredColorScheme(.dark)
        .task { await model.load() }
        .interactiveDismissDisabled(model.hasChanges || model.phase == .saving)
        .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
        }
        .confirmationDialog("Revert to the photo as saved?", isPresented: $confirmRevert, titleVisibility: .visible) {
            Button("Revert to Original", role: .destructive) {
                Task { if await model.revertInPhotos() { dismiss() } }
            }
        } message: {
            Text("Removes every edit to this photo in Photos, including ones made in the Photos app.")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView("Opening RAW…").frame(maxWidth: .infinity, maxHeight: .infinity).tint(.white)
        case .failed(let reason):
            ContentUnavailableView("Can't edit this photo", systemImage: "exclamationmark.triangle", description: Text(reason))
        case .ready, .saving:
            GeometryReader { geo in
                let scopes = showScopes && model.tool != .crop
                VStack(spacing: 0) {
                    EditorCanvas(model: model)
                        .frame(maxWidth: .infinity)
                        .frame(height: canvasHeight(in: geo.size, scopes: scopes))
                    if scopes {
                        ScopesPanel(model: model).frame(height: Self.scopesHeight).padding(.horizontal, 8).padding(.top, 6)
                    }
                    Picker("Tool", selection: $model.tool) {
                        ForEach(EditorModel.Tool.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    // Whatever the picture doesn't need goes to the sliders.
                    ToolPanel(model: model)
                        .frame(maxHeight: .infinity)
                }
            }
            .overlay(alignment: .top) {
                if let message = model.message {
                    Text(message)
                        .font(.footnote)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity)
                }
            }
            .overlay {
                if model.phase == .saving {
                    ZStack {
                        Color.black.opacity(0.5)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let stage = model.saveStage
                            let seconds = stage.map { Int(context.date.timeIntervalSince($0.since)) } ?? 0
                            ProgressView {
                                VStack(spacing: 4) {
                                    Text(stage?.text ?? "Saving…")
                                    Text("\(seconds) s").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                            .tint(.white)
                        }
                    }
                    .ignoresSafeArea()
                }
            }
        }
    }

    private static let scopesHeight: CGFloat = 156
    private static let pickerHeight: CGFloat = 48
    private static let minToolHeight: CGFloat = 200
    /// EditorCanvas's padding on each side.
    private static let canvasPadding: CGFloat = 8

    /// The picture's height at full width, capped so the tools keep at least `minToolHeight`.
    /// A landscape photo leaves the rest of the screen to the sliders instead of letterboxing.
    private func canvasHeight(in size: CGSize, scopes: Bool) -> CGFloat {
        let fixed = (scopes ? Self.scopesHeight : 0) + Self.pickerHeight
        let available = max(120, size.height - fixed - Self.minToolHeight)
        guard let image = model.preview, image.size.width > 0 else { return available }
        let fitted = (size.width - 2 * Self.canvasPadding) * image.size.height / image.size.width + 2 * Self.canvasPadding
        return min(available, fitted)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") {
                if model.hasChanges { confirmDiscard = true } else { dismiss() }
            }
            .disabled(model.phase == .saving)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.phase == .ready {
                Button {
                    showScopes.toggle()
                } label: {
                    Image(systemName: showScopes ? "scope" : "circle.dashed")
                }
                .accessibilityLabel(showScopes ? "Hide scopes" : "Show scopes")
                Menu {
                    Button("Reset Sliders", systemImage: "arrow.counterclockwise") { model.reset() }
                    if model.hasChanges {
                        Button("Undo Changes", systemImage: "arrow.uturn.backward") { model.undoChanges() }
                    }
                    if model.wasEdited {
                        Button("Revert to Original…", systemImage: "trash", role: .destructive) { confirmRevert = true }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                Button("Done") {
                    Task { if await model.save() { dismiss() } }
                }
                .bold()
                .disabled(!model.hasChanges && !model.wasEdited)
            }
        }
    }
}

// MARK: Picture

/// The edited picture. Press and hold to see it before this edit; with the dropper armed, a
/// tap sets white balance; in Crop, the crop frame is drawn over the straightened picture.
private struct EditorCanvas: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        GeometryReader { geo in
            if let image = model.preview {
                if model.tool == .crop {
                    let fitted = fit(image.size, in: geo.size)
                    ZStack {
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: fitted.width, height: fitted.height)
                        CropOverlay(crop: $model.settings.crop, aspect: model.cropAspect(imageSize: image.size))
                            .frame(width: fitted.width, height: fitted.height)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    // Pinch or double-tap to zoom (to about 8 screen pixels per image pixel), drag to pan; tap with the dropper; hold for Before.
                    ZoomableImage(image: image, maxZoom: 40,
                                  onVisibleRect: { model.setVisibleRect($0) },
                                  onTap: { point in if model.pickingNeutral { model.pickNeutral(at: point) } },
                                  onHold: { model.showingOriginal = $0 },
                                  detail: model.detail)
                        .overlay(alignment: .topLeading) {
                            if model.showingOriginal {
                                Text("Before").font(.caption.bold()).padding(6)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .padding(8)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            } else {
                ProgressView().tint(.white).frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .padding(8)
    }

    private func fit(_ image: CGSize, in space: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, space.width > 0, space.height > 0 else { return .zero }
        let s = min(space.width / image.width, space.height / image.height)
        return CGSize(width: image.width * s, height: image.height * s)
    }
}

// MARK: Tools

private struct ToolPanel: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                switch model.tool {
                case .light:
                    EditSlider("Exposure", value: $model.settings.exposure, range: -3...3, format: "%+.2f EV", model: model)
                    EditSlider("Smart Contrast", value: $model.settings.smartContrast, range: 0...1, model: model)
                    EditSlider("Highlights", value: $model.settings.highlights, model: model)
                    EditSlider("Shadows", value: $model.settings.shadows, model: model)
                    EditSlider("Whites", value: $model.settings.whites, model: model)
                    EditSlider("Blacks", value: $model.settings.blacks, model: model)
                    EditSlider("Dehaze", value: $model.settings.dehaze, model: model)
                case .color:
                    WhiteBalanceControls(model: model)
                    EditSlider("Vibrance", value: $model.settings.vibrance, model: model)
                    EditSlider("Saturation", value: $model.settings.saturation, model: model)
                case .masks:
                    MaskControls(model: model)
                case .crop:
                    CropControls(model: model)
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
    }
}

/// A labelled slider; −1…1 shown as −100…100 unless a format is given. Double-tap the label
/// to reset it.
private struct EditSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String?
    let defaultValue: Double
    let model: EditorModel
    var display: ((Double) -> String)?

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = -1...1, format: String? = nil,
         defaultValue: Double = 0, model: EditorModel, display: ((Double) -> String)? = nil) {
        self.title = title
        _value = value
        self.range = range
        self.format = format
        self.defaultValue = defaultValue
        self.model = model
        self.display = display
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(label).font(.subheadline.monospacedDigit()).foregroundStyle(value == defaultValue ? .secondary : .primary)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { value = defaultValue }
            Slider(value: $value, in: range) { editing in model.setDragging(editing) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Double-tap the name to reset")
    }

    private var label: String {
        if let display { return display(value) }
        if let format { return String(format: format, value) }
        return String(Int((value * 100).rounded()))
    }
}

/// Temperature and tint as offsets from as shot (temperature on a mired scale, so equal
/// slider steps look like equal colour steps), plus the dropper.
private struct WhiteBalanceControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        if let source = model.source {
            let asShot = source.asShotTemperature
            HStack(alignment: .lastTextBaseline) {
                SectionHeader("White Balance")
                Spacer()
                Button {
                    model.pickingNeutral.toggle()
                } label: {
                    Label(model.pickingNeutral ? "Tap something grey" : "Pick Grey", systemImage: "eyedropper")
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                .tint(model.pickingNeutral ? .accentColor : .gray)
                Button("As Shot") {
                    model.settings.temperature = nil
                    model.settings.tint = nil
                }
                .font(.subheadline)
                .buttonStyle(.bordered)
                .tint(.gray)
                .disabled(model.settings.temperature == nil && model.settings.tint == nil)
            }
            .padding(.vertical, 4)
            EditSlider("Temperature", value: Binding(
                get: { Self.position(model.settings.temperature ?? asShot, asShot: asShot) },
                set: { model.settings.temperature = abs($0) < 0.005 ? nil : Self.kelvin($0, asShot: asShot) }),
                       model: model, display: { Self.kelvinLabel(Self.kelvin($0, asShot: asShot)) })
            EditSlider("Tint", value: Binding(
                get: { ((model.settings.tint ?? source.asShotTint) - source.asShotTint) / 100 },
                set: { model.settings.tint = abs($0) < 0.005 ? nil : source.asShotTint + $0 * 100 }),
                       model: model, display: { String(format: "%+.0f", $0 * 100) })
        }
    }

    /// Slider −1…1 ↔ kelvin: ±150 mired around as shot (warmer to the right).
    static func kelvin(_ position: Double, asShot: Double) -> Double {
        min(max(1e6 / max(1e6 / asShot - position * 150, 20), 2000), 50000)
    }

    static func position(_ kelvin: Double, asShot: Double) -> Double {
        min(max((1e6 / asShot - 1e6 / kelvin) / 150, -1), 1)
    }

    static func kelvinLabel(_ k: Double) -> String { "\(Int((k / 50).rounded()) * 50) K" }
}

/// A group title in a tool panel: small caps-style, dimmer and spaced well above the sliders so
/// it doesn't read as another slider's label.
private struct SectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 16)
            .padding(.bottom, 2)
    }
}

/// Local adjustments inside a mask: People (Vision's person mask, plus skin), or Sky, Greenery
/// and Water from the scene model. Scene masks leave people out, so brightening a sky doesn't
/// brighten the person in front of it.
private struct MaskControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(MaskTarget.allCases) { target in
                    Button {
                        model.maskTarget = target
                    } label: {
                        Label(target.rawValue, systemImage: target.systemImage)
                            .font(.subheadline)
                            .overlay(alignment: .topTrailing) {
                                // A dot on masks that have adjustments.
                                if isEdited(target) {
                                    Circle().fill(Color.accentColor).frame(width: 6, height: 6).offset(x: 6, y: -4)
                                }
                            }
                    }
                    .buttonStyle(.bordered)
                    .tint(model.maskTarget == target ? .accentColor : .gray)
                    .opacity(model.isAvailable(target) || isFinding(target) ? 1 : 0.5)
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        HStack {
            status
            Spacer()
            Toggle("Show Mask", isOn: $model.showMask)
                .toggleStyle(.button)
                .font(.subheadline)
                .disabled(!model.isAvailable(model.maskTarget))
        }
        .padding(.vertical, 4)
        Group {
            if let keyPath = model.maskTarget.adjustments {
                SceneMaskSliders(model: model, keyPath: keyPath)
            } else {
                SectionHeader("People")
                EditSlider("Exposure", value: $model.settings.peopleExposure, range: -2...2, format: "%+.2f EV", model: model)
                EditSlider("Contrast", value: $model.settings.peopleContrast, model: model)
                SectionHeader("Skin")
                EditSlider("Warmth", value: $model.settings.skinWarmth, model: model)
                EditSlider("Saturation", value: $model.settings.skinSaturation, model: model)
                EditSlider("Hue", value: $model.settings.skinHue, model: model,
                           display: { v in v == 0 ? "0" : String(format: "%+.0f %@", v * 100, v < 0 ? "red" : "yellow") })
            }
        }
        .disabled(!model.isAvailable(model.maskTarget))
    }

    @ViewBuilder private var status: some View {
        let target = model.maskTarget
        if let group = target.group {
            switch model.scene {
            case .unknown, .finding:
                ProgressView().controlSize(.small)
                Text("Finding \(target.rawValue.lowercased())…").font(.subheadline).foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                Text("Couldn't find scene masks").font(.subheadline).foregroundStyle(.secondary)
            case .found(let mask):
                if mask.has(group) {
                    Text("\(target.rawValue): \(percent(mask.coverage[group] ?? 0)) of the photo")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text("No \(target.rawValue.lowercased()) found in this photo").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } else {
            switch model.people {
            case .unknown, .finding:
                ProgressView().controlSize(.small)
                Text("Finding people…").font(.subheadline).foregroundStyle(.secondary)
            case .none:
                Image(systemName: "person.slash").foregroundStyle(.secondary)
                Text("No people found in this photo").font(.subheadline).foregroundStyle(.secondary)
            case .found(let mask):
                Text("People: \(percent(mask.personCoverage)) of the photo, skin \(percent(mask.skinCoverage))")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    /// Still looking (so not dimmed yet).
    private func isFinding(_ target: MaskTarget) -> Bool {
        if target.group == nil {
            switch model.people { case .unknown, .finding: return true; default: return false }
        }
        switch model.scene { case .unknown, .finding: return true; default: return false }
    }

    private func isEdited(_ target: MaskTarget) -> Bool {
        if let keyPath = target.adjustments { return !model.settings[keyPath: keyPath].isIdentity }
        return model.settings.usesPeople
    }

    private func percent(_ v: Double) -> String { v < 0.01 ? "<1%" : "\(Int((v * 100).rounded()))%" }
}

/// Exposure, contrast and colour inside one scene mask.
private struct SceneMaskSliders: View {
    @ObservedObject var model: EditorModel
    let keyPath: WritableKeyPath<EditSettings, EditSettings.MaskAdjustments>

    var body: some View {
        SectionHeader("Light")
        EditSlider("Exposure", value: binding(\.exposure), range: -2...2, format: "%+.2f EV", model: model)
        EditSlider("Contrast", value: binding(\.contrast), model: model)
        SectionHeader("Color")
        EditSlider("Warmth", value: binding(\.warmth), model: model)
        EditSlider("Saturation", value: binding(\.saturation), model: model)
        EditSlider("Hue", value: binding(\.hue), model: model)
    }

    private func binding(_ field: WritableKeyPath<EditSettings.MaskAdjustments, Double>) -> Binding<Double> {
        let path = keyPath.appending(path: field)
        return Binding(get: { model.settings[keyPath: path] }, set: { model.settings[keyPath: path] = $0 })
    }
}

private struct CropControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(CropAspect.allCases) { aspect in
                        Button(aspect.label) { model.setAspect(aspect) }
                            .buttonStyle(.bordered)
                            .tint(model.aspect == aspect ? .accentColor : .gray)
                            .font(.subheadline)
                    }
                    if model.aspect.ratio != nil, model.aspect != .square {
                        Button {
                            model.cropPortrait.toggle()
                            model.setAspect(model.aspect)
                        } label: {
                            Image(systemName: "rectangle.portrait.rotate")
                        }
                        .buttonStyle(.bordered)
                        .tint(.gray)
                        .accessibilityLabel("Swap orientation")
                    }
                }
            }
            .scrollIndicators(.hidden)
            EditSlider("Straighten", value: $model.settings.straighten, range: -15...15, format: "%+.1f°", model: model)
            Button("Reset Crop") {
                model.settings.crop = .full
                model.settings.straighten = 0
            }
            .font(.subheadline)
            .disabled(model.settings.crop.isFull && model.settings.straighten == 0)
        }
        .padding(.top, 4)
    }
}
