import FujiDropKit
import SwiftUI
import UniformTypeIdentifiers

/// Full-screen editor for a saved photo: the picture, a vectorscope and luma waveform, and the
/// Stock / Light / Color / Masks / Noise / Crop tools (classic edits: Film instead of Stock,
/// after Color). Saving renders the full-size photo and stores it as a Photos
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
                        ForEach(model.tools) { Text($0.rawValue).tag($0) }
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

    private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                switch model.tool {
                case .light where model.settings.usesFilm:
                    // The film path: tone changes the light reaching the stock (FilmLight).
                    EditSlider("Exposure", value: $model.settings.exposure, range: -3...3, format: "%+.2f EV", model: model)
                    EditSlider("Contrast", value: $model.settings.contrast, model: model)
                    EditSlider("Highlights", value: $model.settings.highlights, model: model)
                    EditSlider("Highlights · Local", value: $model.settings.highlightsLocal, range: 0...1,
                               defaultValue: FilmTuning.highlightsLocal, model: model, display: percent)
                    EditSlider("Shadows", value: $model.settings.shadows, model: model)
                    EditSlider("Shadows · Local", value: $model.settings.shadowsLocal, range: 0...1,
                               defaultValue: FilmTuning.shadowsLocal, model: model, display: percent)
                    EditSlider("Whites", value: $model.settings.whites, model: model)
                    EditSlider("Blacks", value: $model.settings.blacks, model: model)
                    EditSlider("Dehaze", value: $model.settings.dehaze, model: model)
                    Caption("Local: how much of Highlights and Shadows follows each area's brightness rather than each pixel's.")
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
                case .stock:
                    StockControls(model: model)
                case .film:
                    FilmControls(model: model)
                case .masks:
                    MaskControls(model: model)
                case .noise:
                    NoiseControls(model: model)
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
            HStack(alignment: .lastTextBaseline) {
                SectionHeader("White Balance")
                Spacer()
                Button {
                    model.pickingNeutral.toggle()
                } label: {
                    Label(model.pickingNeutral ? "Tap something grey" : "Pick Grey", systemImage: "eyedropper")
                        .font(.subheadline)
                }
                .chipStyle(selected: model.pickingNeutral)
                Button("As Shot") {
                    model.settings.temperature = nil
                    model.settings.tint = nil
                }
                .font(.subheadline)
                .chipStyle(selected: false)
                .disabled(model.settings.temperature == nil && model.settings.tint == nil)
            }
            .padding(.vertical, 4)
            EditSlider("Temperature", value: Binding(
                get: { Self.position(model.settings.temperature ?? source.asShotTemperature, in: source) },
                set: { model.settings.temperature = abs($0) < 0.005 ? nil : Self.kelvin($0, in: source) }),
                       model: model, display: { Self.kelvinLabel(Self.kelvin($0, in: source)) })
            EditSlider("Tint", value: Binding(
                get: { ((model.settings.tint ?? source.asShotTint) - source.asShotTint) / 100 },
                set: { model.settings.tint = abs($0) < 0.005 ? nil : source.asShotTint + $0 * 100 }),
                       model: model, display: { String(format: "%+.0f", $0 * 100) })
        }
    }

    /// Slider −1…1 ↔ kelvin: ±150 mired around as shot (warmer to the right).
    static func kelvin(_ position: Double, in source: EditRenderer.Source) -> Double {
        source.kelvin(miredOffset: position * 150)
    }

    static func position(_ kelvin: Double, in source: EditRenderer.Source) -> Double {
        min(max(source.miredOffset(of: kelvin) / 150, -1), 1)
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

/// Film (classic edits): a look (built in, or an imported `.cube`) faded in with Intensity, then
/// the effects. Switching looks keeps the intensity, so looks compare at the same strength.
private struct FilmControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        LooksPicker(model: model)
        EffectsControls(model: model)
    }
}

/// Stock (film engine, `docs/FILM-PLAN.md`): the first step of an edit. Each stock as a small
/// picture of this photo through it (`EditorModel.stockThumbnails`): Standard, the films, then
/// imported `.cube` tables as custom stocks (Standard, then the table), Import LUT, and Classic
/// (the editor's own pipeline, for comparing; only with the developer setting). Then the stock's one line, Intensity
/// (mixing with Standard; none on Standard) and its effects.
private struct StockControls: View {
    @ObservedObject var model: EditorModel
    @State private var importing = false
    @AppStorage(EditorModel.filmEngineKey) private var filmEngine = false

    var body: some View {
        let choice = StockChoice(model.settings)
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(StockLibrary.all) { stock in
                    card(stock.name, choice: .stock(stock.id), selected: choice == .stock(stock.id))
                }
                ForEach(model.customLooks) { ref in
                    card(ref.name, choice: .custom(ref), selected: choice == .custom(ref))
                        .contextMenu {
                            Button("Remove Stock", systemImage: "trash", role: .destructive) { model.removeLook(ref) }
                        }
                }
                Button { importing = true } label: { tile(systemImage: "plus", title: "Import LUT", selected: false) }
                    .buttonStyle(.plain)
                // Only with the developer setting on: without it, the Stock tool goes with Classic
                // and there'd be no way back.
                if filmEngine {
                    Button { model.settings.stock = nil } label: {
                        tile(systemImage: "slider.horizontal.3", title: "Classic", selected: choice == nil)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data]) { result in
            if case .success(let url) = result { model.importStock(from: url) }
        }
        Caption(caption(choice) + (choice?.intensity == nil ? "" : " The pictures show each stock at full Intensity."))
        if let path = choice?.intensity {
            EditSlider("Intensity", value: Binding(get: { model.settings[keyPath: path] }, set: { model.settings[keyPath: path] = $0 }),
                       range: 0...1, defaultValue: 1, model: model, display: { "\(Int(($0 * 100).rounded()))%" })
        }
        // Import LUT above makes a custom stock: the looks' own one would be a second file
        // importer in the same view, which SwiftUI may not present.
        if choice == nil { LooksPicker(model: model, canImport: false) }
        EffectsControls(model: model)
    }

    private func caption(_ choice: StockChoice?) -> String {
        switch choice {
        case nil:
            return "Classic: the editor's own pipeline (Apple's render, then the sliders), for comparing. Developer setting."
        case .stock(let id):
            return StockLibrary.stock(id)?.header.description ?? "Not on this device: shown as Standard."
        case .custom(let ref):
            return model.customLookMissing
                ? "\(ref.name) isn't on this device (removed, or imported on another one): import it again to see it."
                : "Imported LUT, after Standard. Made for Rec.709 / sRGB pictures; LUTs for log footage will look wrong. Press and hold to remove."
        }
    }

    private func card(_ title: String, choice: StockChoice, selected: Bool) -> some View {
        Button { model.settings = choice.applied(to: model.settings) } label: {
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

/// The built-in looks and imported `.cube` looks of a classic edit, with Intensity.
private struct LooksPicker: View {
    @ObservedObject var model: EditorModel
    /// Offers Import LUT (with its file importer).
    var canImport = true
    @State private var importing = false

    var body: some View { looks }

    @ViewBuilder private var looks: some View {
        if canImport {
            row.fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data]) { result in
                if case .success(let url) = result { model.importLook(from: url) }
            }
        } else {
            row
        }
        if model.settings.look != nil {
            EditSlider("Intensity", value: $model.settings.lookAmount, range: 0...1, defaultValue: 1, model: model,
                       display: { "\(Int(($0 * 100).rounded()))%" })
        }
        Caption(lookCaption)
    }

    private var row: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("None", selected: model.settings.look == nil) {
                    model.settings.lookAmount = 1
                    model.settings.look = nil
                }
                ForEach(FilmLook.allCases) { look in
                    chip(look.name, look: .film(look))
                }
                ForEach(model.customLooks) { ref in
                    chip(ref.name, look: .imported(ref))
                    .contextMenu {
                        Button("Remove Look", systemImage: "trash", role: .destructive) { model.removeLook(ref) }
                    }
                }
                if canImport {
                    Button {
                        importing = true
                    } label: {
                        Label("Import LUT", systemImage: "plus").font(.subheadline)
                    }
                    .chipStyle(selected: false)
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
    }

    private var lookCaption: String {
        switch model.settings.look {
        case .imported(let ref):
            return model.customLookMissing
                ? "\(ref.name) isn't on this device (removed, or imported on another one): import it again to see it."
                : "Imported look. Made for Rec.709 / sRGB pictures; LUTs for log footage will look wrong. Press and hold a look to remove it."
        case .film(let look):
            return look.summary
        case nil:
            return "Pick a film look, then fade it in or out with Intensity, or import your own .cube LUT. Light and Color adjustments still apply."
        }
    }

    /// A look's chip: picking it keeps the intensity, so looks compare at the same strength.
    private func chip(_ title: String, look: Look) -> some View {
        chip(title, selected: model.settings.look == look) { model.settings.look = look }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline).lineLimit(1)
        }
        .chipStyle(selected: selected)
    }
}

/// Halation, vignette and grain: a classic edit's film effects, a stock's effects.
private struct EffectsControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        SectionHeader("Optics")
        EditSlider("Halation", value: $model.settings.halation, range: 0...1, model: model)
        EditSlider("Vignette", value: $model.settings.vignette, model: model)
        SectionHeader("Grain")
        EditSlider("Amount", value: $model.settings.grain, range: 0...1, model: model)
        EditSlider("Size", value: $model.settings.grainSize, range: 0...1, defaultValue: EditSettings.defaultGrainSize, model: model,
                   display: { $0 < 0.34 ? "Fine" : $0 < 0.67 ? "Medium" : "Coarse" })
            .disabled(model.settings.grain <= 0.001)
        Caption("Zoom in to judge grain and halation: like film, they mostly disappear when the whole picture is small.")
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
                                if target.regions.contains(where: { !model.settings[$0].isIdentity })
                                    || (target == .faces && model.settings.usesFaces) {
                                    Circle().fill(Color.accentColor).frame(width: 6, height: 6).offset(x: 6, y: -4)
                                }
                            }
                    }
                    .chipStyle(selected: model.maskTarget == target)
                    .opacity(model.masks.isFinding || model.isAvailable(target) ? 1 : 0.5)
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        HStack {
            if model.masks.isFinding { ProgressView().controlSize(.small) }
            Text(status).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Toggle("Show Mask", isOn: $model.showMask)
                .toggleStyle(.button)
                .font(.subheadline)
                .disabled(!model.isAvailable(model.maskTarget))
        }
        .padding(.vertical, 4)
        ForEach(model.maskTarget.regions, id: \.self) { region in
            MaskSliders(model: model, region: region)
        }
        .disabled(!model.isAvailable(model.maskTarget))
        if model.maskTarget == .faces {
            Group {
                SectionHeader("Enhance")
                EditSlider("Skin", value: $model.settings.faceSkin, range: 0...1, model: model, display: Self.wholePercent)
                EditSlider("Eyes", value: $model.settings.faceEyes, range: 0...1, model: model, display: Self.wholePercent)
                EditSlider("Teeth & Lips", value: $model.settings.faceMouth, range: 0...1, model: model, display: Self.wholePercent)
            }
            .disabled(!model.isAvailable(.faces))
        }
    }

    private var status: String {
        let target = model.maskTarget, name = target.rawValue.lowercased()
        switch model.masks {
        case .unknown, .finding: return "Finding \(name)…"
        case .failed: return "Couldn't find masks"
        case .found(let masks):
            if target.regions.first?.sceneGroup != nil, masks.scene == nil { return "Couldn't find scene masks" }
            guard model.isAvailable(target) else { return "No \(name) found in this photo" }
            if target == .faces, let parts = masks.faces {
                let found = FaceParts.Part.allCases.filter { parts.mask($0) != nil }
                return "\(parts.faces.count) face\(parts.faces.count == 1 ? "" : "s"): " + found.map(\.label).joined(separator: ", ")
            }
            if target == .people {
                return "People: \(percent(masks.coverage(.person))) of the photo, skin \(percent(masks.coverage(.skin)))"
            }
            return "\(target.rawValue): \(percent(masks.coverage(target.regions[0]))) of the photo"
        }
    }

    /// A 0…1 slider as 0…100.
    private static func wholePercent(_ v: Double) -> String { "\(Int((v * 100).rounded()))" }

    private func percent(_ v: Double?) -> String {
        let v = v ?? 0
        return v < 0.01 ? "<1%" : "\(Int((v * 100).rounded()))%"
    }
}

/// One region's sliders: exposure and contrast where it has tone, warmth, saturation and hue
/// where it has colour.
private struct MaskSliders: View {
    @ObservedObject var model: EditorModel
    let region: MaskRegion

    var body: some View {
        if region.hasTone {
            SectionHeader(region == .person ? "People" : "Light")
            EditSlider("Exposure", value: binding(\.exposure), range: -2...2, format: "%+.2f EV", model: model)
            EditSlider("Contrast", value: binding(\.contrast), model: model)
        }
        if region.hasColour {
            SectionHeader(region == .skin ? "Skin" : "Color")
            EditSlider("Warmth", value: binding(\.warmth), model: model)
            EditSlider("Saturation", value: binding(\.saturation), model: model)
            EditSlider("Hue", value: binding(\.hue), model: model,
                       display: { v in v == 0 ? "0" : String(format: "%+.0f %@", v * 100, v < 0 ? "red" : "yellow") })
        }
    }

    private func binding(_ field: WritableKeyPath<EditSettings.MaskAdjustments, Double>) -> Binding<Double> {
        Binding(get: { model.settings[region][keyPath: field] },
                set: { model.settings[region][keyPath: field] = $0 })
    }
}

/// Apple's noise reduction and sharpening (RAFs, starting from values tuned for the ISO).
private struct NoiseControls: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 2) {
            if let tuned = model.tunedNoise {
                slider("Noise Reduction", \.luminance, tuned)
                slider("Color Noise", \.color, tuned)
                slider("Sharpening", \.sharpness, tuned)
                Caption(caption)
            } else {
                Caption("This RAW is a DNG: Core Image has no noise reduction for it. A merged photo's noise was already averaged out by Merge.")
            }
        }
        .padding(.top, 4)
    }

    private var caption: String {
        let iso = model.source?.iso.map { "ISO \(Int($0))" } ?? "this ISO"
        return "Starts tuned for \(iso). Zoom in to judge: the full picture is too small to show noise."
    }

    private func slider(_ title: String, _ path: WritableKeyPath<EditSettings.Noise, Double>,
                        _ tuned: EditSettings.Noise) -> some View {
        EditSlider(title, value: Binding(
            get: { (model.settings.noise ?? tuned)[keyPath: path] },
            set: {
                var n = model.settings.noise ?? tuned
                n[keyPath: path] = $0
                model.settings.noise = n
            }), range: 0...1, defaultValue: tuned[keyPath: path], model: model)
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
                            .chipStyle(selected: model.aspect == aspect)
                            .font(.subheadline)
                    }
                    if model.aspect.ratio != nil, model.aspect != .square {
                        Button {
                            model.cropPortrait.toggle()
                            model.setAspect(model.aspect)
                        } label: {
                            Image(systemName: "rectangle.portrait.rotate")
                        }
                        .chipStyle(selected: false)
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
        }
    }
}

/// The editor's chips: bordered, accent when selected.
private extension View {
    func chipStyle(selected: Bool) -> some View {
        buttonStyle(.bordered).tint(selected ? .accentColor : .gray)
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
    }
}
