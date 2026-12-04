import Combine
import CoreImage
import FujiDropKit
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ImageIO

/// One photo open in the editor: the RAW copied out of Photos, the settings being edited, and
/// a live preview with scopes.
///
/// Preview: the RAW is decoded once at screen size (~50 ms on an iPhone 16) and cached; every
/// other change re-runs the rest of the pipeline on that cache (2–4 ms). While exposure or white
/// balance are being dragged, the cache is adjusted approximately; letting go decodes again with
/// the exact values. The saved photo is rendered by the same code at full size.
///
/// Noise: a RAF starts with noise reduction tuned for its ISO (`NoiseTuning`). Averaging frames
/// happens before saving, in Merge (`FrameMerger`); a merged DNG has no noise sliders.
@MainActor
final class EditorModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case ready
        case saving
        case failed(String)
    }

    /// Picking the stock is an edit's first step.
    enum Tool: String, CaseIterable, Identifiable {
        case stock = "Stock", light = "Light", color = "Color", masks = "Masks", detail = "Detail", crop = "Crop"
        var id: String { rawValue }

        /// The edit values this tool sets.
        var part: EditSettings.Part {
            switch self {
            case .stock: return .stock
            case .light: return .light
            case .color: return .color
            case .masks: return .masks
            case .detail: return .detail
            case .crop: return .geometry
            }
        }

        var systemImage: String {
            switch self {
            case .stock: return "film"
            case .light: return "sun.max"
            case .color: return "paintpalette"
            case .masks: return "circle.dashed.inset.filled"
            case .detail: return "triangle.lefthalf.filled"
            case .crop: return "crop.rotate"
            }
        }
    }

    /// The Color tool's pages: white balance, vibrance and saturation; the colour mixer; the wheels.
    enum ColorPage: String, CaseIterable, Identifiable {
        case basic = "Basic", mixer = "Mixer", wheels = "Wheels"
        var id: String { rawValue }
    }
    @Published var colorPage = ColorPage.basic {
        didSet {
            guard colorPage != oldValue else { return }
            // As for `tool`: a wheel or slider torn down mid-drag, and the dropper (Basic's).
            if dragging { setDragging(nil) }
            if colorPage != .basic { pickingNeutral = false }
        }
    }
    /// The mixer's selected colour.
    @Published var mixerColor = MixerColor.red

    @Published private(set) var phase = Phase.loading
    @Published var settings = EditSettings() {
        didSet {
            guard settings != oldValue else { return }
            // The tool bar's dots are hidden mid-drag: worked out when it ends.
            if !dragging { updateAdjustedTools() }
            pictureChanged()
            scheduleAutosave()
        }
    }
    /// The tools whose values differ from a new edit's (their dots in the tool bar).
    @Published private(set) var adjustedTools: Set<Tool> = []

    private func updateAdjustedTools() {
        let adjusted = Set(Tool.allCases.filter { settings.differs(in: $0.part, from: fresh) })
        if adjusted != adjustedTools { adjustedTools = adjusted }
    }
    @Published var tool = Tool.stock {
        didSet {
            guard tool != oldValue else { return }
            if tool == .masks { findMasks() }
            if tool == .stock { scheduleThumbnails() }
            Haptics.selection()
            // A slider torn down mid-drag may never report the drag's end.
            if dragging { setDragging(nil) }
            // The dropper belongs to Color: armed elsewhere, a tap to look closer would set
            // white balance.
            pickingNeutral = false
            pictureChanged()
        }
    }

    /// The Masks tool's people and scene masks, found the first time the tool is used.
    enum MasksState {
        case unknown, finding
        case found(EditMasks)
        case failed(String)

        var masks: EditMasks? { if case .found(let m) = self { return m } else { return nil } }
        var isFinding: Bool { switch self { case .unknown, .finding: return true; default: return false } }
    }

    @Published private(set) var masks = MasksState.unknown
    /// Which mask the Masks tool is adjusting.
    @Published var maskTarget = MaskTarget.people {
        didSet { if maskTarget != oldValue, overlay != nil { overlayChanged() } }
    }
    /// Tints what the selected mask will change (`MaskTarget.tint`), dimming the rest.
    @Published var showMask = false {
        didSet {
            guard showMask != oldValue else { return }
            overlayChanged()
        }
    }
    /// A mask chip tapped: selects it.
    func selectMask(_ target: MaskTarget) {
        if target != maskTarget { Haptics.selection() }
        maskTarget = target
    }

    /// The mask tint shown now, if any.
    private var overlay: MaskTarget? { showMask && tool == .masks ? maskTarget : nil }
    /// Whether the picture carries a mask tint (the sharp zoomed area, which has none, hides).
    var showsMaskOverlay: Bool { overlay != nil }

    /// The mask tint came or went: the picture is redrawn (the edit is the same, so the sharp
    /// zoomed area stays, hidden while the tint shows).
    private func overlayChanged() {
        requestRender()
        if overlay == nil, detail == nil { scheduleDetail() }
    }
    /// Shows the photo before this edit (press and hold the picture).
    @Published var showingOriginal = false {
        didSet {
            guard showingOriginal != oldValue else { return }
            Haptics.peek()
            pictureChanged()
        }
    }
    /// A full-resolution rendering of the zoomed-in area, drawn over the preview.
    @Published private(set) var detail: (image: UIImage, rect: CGRect)?
    @Published private(set) var preview: UIImage?
    /// The scopes' traces: their own object, so panning (which measures them again for each
    /// step) redraws only the scopes, not the whole editor.
    let scopes = ScopeTraces()
    @Published var scopeZoom: Double = 1 {
        didSet { if scopeZoom != oldValue { requestRender(); scheduleDetail() } }
    }
    /// White-balance dropper armed: the next tap on the picture sets white balance.
    @Published var pickingNeutral = false

    /// A line over the top of the picture.
    struct Message: Equatable {
        enum Kind {
            /// Work under way ("Setting white balance…"): stays until it's replaced.
            case progress
            /// Something worth knowing: fades after a few seconds, or on a tap.
            case note
            /// Something went wrong: stays until tapped.
            case error
        }
        /// What it's about, for clearing it when that's done, without clearing something
        /// else said since.
        enum Topic { case whiteBalance, importStock }
        let text: String
        let kind: Kind
        var topic: Topic?
    }
    @Published private(set) var message: Message?
    private var messageTimer: Task<Void, Never>?

    /// Shows `text` over the picture. Notes fade on their own, after time to read them.
    private func say(_ text: String, _ kind: Message.Kind = .note, about topic: Message.Topic? = nil) {
        messageTimer?.cancel()
        message = Message(text: text, kind: kind, topic: topic)
        guard kind == .note else { return }
        // About three words a second, never under four seconds.
        let seconds = max(4, Double(text.split(separator: " ").count) / 3)
        messageTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }

    private func clearMessage() {
        messageTimer?.cancel()
        message = nil
    }

    /// Clears the message if it's (still) about `topic`.
    private func clearMessage(about topic: Message.Topic) {
        if message?.topic == topic { clearMessage() }
    }

    /// A tap on the message: hides it, unless it's work still under way.
    func dismissMessage() {
        if message?.kind != .progress { clearMessage() }
    }
    /// What saving is doing now, and since when, for the saving overlay.
    @Published private(set) var saveStage: (text: String, since: Date)?

    let target: EditTarget
    let name: String
    private(set) var source: EditRenderer.Source?
    private var session: PhotoEditor.Session?
    /// Settings when opened, for Cancel's "discard changes?" and Reset.
    private(set) var opened = EditSettings()
    /// A new edit of this photo (`EditSettings.cleared` at its base exposure, tuned noise
    /// reduction): what Reset goes back to, and what the tool bar's dots compare with.
    private var fresh = EditSettings()
    private let folder: URL

    /// A slider is being dragged: approximate decode changes instead of decoding.
    /// The slider being dragged, if any (`EditSlider`'s id): everything but the picture, the
    /// scopes and that slider fades.
    @Published private(set) var activeSlider: UUID?
    var dragging: Bool { activeSlider != nil }
    /// The picture is zoomed in.
    @Published private(set) var zoomed = false
    /// Whether Auto floats on the picture: not while a slider drags, Before shows, the picture
    /// is zoomed or cropped, or the dropper is armed (unless it's running).
    var showsAutoOnPicture: Bool {
        preview != nil && (autoRunning
            || !(tool == .crop || showingOriginal || dragging || zoomed || pickingNeutral))
    }
    private var pending = false
    private var rendering = false
    private let cache = DecodeCache()
    /// What's measured of the photo (decode, analysis, faces, people, subject, scene, masks,
    /// Auto's scene), shared by the preview, the thumbnails, Masks, Auto and saving
    /// (`PhotoReading`). Set once the source is open.
    private var reading: PhotoReading?
    /// Whether the background measuring (`primeReading`) has started.
    private var primed = false
    /// The latest measurements, reused for the sharp zoomed-in area.
    private var analysis: EditAnalysis?

    /// Writes to the app's log (Settings › Log, and the console under "FujiDrop").
    private let log: (String) -> Void

    init(target: EditTarget, name: String, log: @escaping (String) -> Void) {
        self.target = target
        self.name = name
        self.log = log
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Editor", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        AppLibrary.shared.editorOpened()
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
        reading?.cancel()
    }

    var hasChanges: Bool { settings != opened }

    /// Whether the photo had an edit (from Keepers or elsewhere) when it was opened.
    private(set) var wasEdited = false

    func load() async {
        do {
            let raw: URL, saved: EditSettings?
            var notes: [String] = []
            var hadEdit = false
            switch target {
            case .photos(let assetID):
                let session = try await PhotoEditor.open(assetID: assetID, into: folder)
                self.session = session
                raw = session.raw
                saved = session.settings
                if session.hasOtherEdit { notes.append("Edited in Photos: saving replaces that edit.") }
                if session.hasNewerEdit { notes.append("Edited in a newer Keepers: saving here replaces that edit.") }
                hadEdit = session.settings != nil || session.hasOtherEdit || session.hasNewerEdit
            case .library(let key, let wanted):
                guard let library = AppLibrary.shared.library else { throw EditorError.notInLibrary }
                let found = if let wanted { await library.variant(wanted, of: key) } else { await library.mainVariant(of: key) }
                guard let variant = found, !variant.deleted else { throw EditorError.notInLibrary }
                libraryVariant = variant.id
                variantName = variant.name
                watchOtherDevices(key: key)
                // Fetched from Google Drive if it isn't on this iPhone (cache cleared, or kept elsewhere).
                raw = try await AppLibrary.shared.originalFile(for: key) { fraction in
                    Task { @MainActor [weak self] in self?.downloadProgress = fraction }
                }
                downloadProgress = nil
                saved = variant.isUnedited ? nil : variant.settings
                hadEdit = !variant.isUnedited
                if variant.isReadOnly {
                    readOnly = true
                    notes.append("Edited in a newer Keepers: you can look, but changes here aren't saved.")
                }
            }
            let source = try await Background.editorRAW { () -> Result<EditRenderer.Source, Error> in
                Result {
                    // Warm the film stocks here, off the main thread, before the Stock tool lists them.
                    _ = StockLibrary.all
                    return try EditRenderer.Source(url: raw)
                }
            }.get()
            self.source = source
            var start = saved ?? .unedited(source)
            if start.needsBaseExposure {
                // Made before the film stocks: it opens on Neutral (Standard), at the exposure a new edit
                // starts at (plus its own Exposure).
                start.baseExposure = source.filmBaseExposure
                start.needsBaseExposure = false
                notes.append("Made before film stocks: it opens on Neutral, and Highlights, Shadows, Whites, Blacks and looks start again. Your saved photo stays as it is until you save.")
            }
            if start.madeOnStack {
                // White balance and noise were set for the stack's DNG: start them again for the
                // RAF, keeping the other sliders.
                start.temperature = nil
                start.tint = nil
                start.noise = source.tunedNoise
                start.madeOnStack = false
                notes.append("This edit was made on a burst stack, which Keepers no longer keeps: white balance and noise start again from the single photo.")
            }
            opened = start
            let reading = PhotoReading(source, baseExposure: start.baseExposure)
            self.reading = reading
            cache.reading = reading
            fresh = start.cleared
            fresh.noise = source.tunedNoise
            wasEdited = hadEdit
            if !notes.isEmpty { say(notes.joined(separator: " ")) }
            phase = .ready
            loadingSettings = true
            settings = start
            loadingSettings = false
            syncAspect()
            if start.needsMasks { findMasks() }
            requestRender()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    // MARK: Editing

    /// A slider's drag starts (`slider`, its id) or ends (nil).
    func setDragging(_ slider: UUID?) {
        activeSlider = slider
        if slider != nil {
            Haptics.prepareNotch()
        } else {
            updateAdjustedTools()
            requestRender()
            scheduleDetail(settle: .zero)
            scheduleThumbnails()
        }
    }

    /// Every slider back to its start (brightness match, tuned noise reduction).
    func reset() {
        if settings != fresh { Haptics.reset() }
        settings = fresh
        syncAspect()
    }

    func undoChanges() {
        if settings != opened { Haptics.reset() }
        settings = opened
        syncAspect()
    }

    /// Whether the tool's Reset would change anything (Masks: the selected mask).
    var canReset: Bool {
        switch tool {
        case .masks, .color: return resettingShown(settings) != settings
        default: return adjustedTools.contains(tool)
        }
    }

    /// What the tool's Reset names: Masks, the selected mask; Color, the page shown.
    var resetName: String {
        switch tool {
        case .masks: return maskTarget.rawValue
        case .color: return colorPage.rawValue
        default: return tool.rawValue
        }
    }

    /// Whether a Color page's values differ from a new edit's (its chip's dot).
    func isAdjusted(_ page: ColorPage) -> Bool { resetting(page, settings) != settings }

    /// The tool's Reset button: its values back to a new edit's; Masks, the selected mask's only; Color, the page shown.
    func resetTool() {
        Haptics.reset()
        settings = resettingShown(settings)
        if tool == .crop { syncAspect() }
    }

    /// `s` with what the tool's Reset covers as a new edit has it: the selected mask, the Color
    /// page shown, or the whole tool.
    private func resettingShown(_ s: EditSettings) -> EditSettings {
        switch tool {
        case .masks: return resettingSelectedMask(s)
        case .color: return resetting(colorPage, s)
        default:
            var s = s
            s.copy(tool.part, from: fresh)
            return s
        }
    }

    /// `s` with one Color page's values as a new edit has them.
    private func resetting(_ page: ColorPage, _ s: EditSettings) -> EditSettings {
        var s = s
        switch page {
        case .basic:
            // The whole tool, then the other pages put back.
            let (mixer, grading) = (s.colorMixer, s.colorGrading)
            s.copy(.color, from: fresh)
            (s.colorMixer, s.colorGrading) = (mixer, grading)
        case .mixer: s.colorMixer = fresh.colorMixer
        case .wheels: s.colorGrading = fresh.colorGrading
        }
        return s
    }

    /// `s` with the selected mask's regions (and for People, Face Enhance) as a new edit has them.
    private func resettingSelectedMask(_ s: EditSettings) -> EditSettings {
        var s = s
        for region in maskTarget.regions { s[region] = fresh[region] }
        if maskTarget == .people {
            (s.faceSkin, s.faceEyes, s.faceTeeth, s.faceLips, s.faceHair) =
                (fresh.faceSkin, fresh.faceEyes, fresh.faceTeeth, fresh.faceLips, fresh.faceHair)
        }
        return s
    }

    /// A tap on the picture with the dropper armed. `point` is normalized in the shown image.
    func pickNeutral(at point: CGPoint) {
        pickingNeutral = false
        guard let source else { return }
        // The shown image is straightened, rotated (and cropped unless the crop tool is open): map back
        // to the decoded image.
        let decodedPoint = EditRenderer.decodedPoint(point, settings: settings, size: source.size, cropShown: tool != .crop)
        let current = settings
        say("Setting white balance…", .progress, about: .whiteBalance)
        Task {
            let wb = await Background.editorRAW { EditRenderer.neutralWhiteBalance(source, at: decodedPoint, settings: current) }
            if let wb {
                Haptics.success()
                settings.temperature = wb.temperature
                settings.tint = wb.tint
                clearMessage(about: .whiteBalance)
            } else {
                Haptics.warning()
                say("Too dark or too bright there. Tap something light grey or white.", about: .whiteBalance)
            }
        }
    }

    // MARK: Auto

    /// Auto is working out its values (`AutoAdjust`, `docs/AUTO-PLAN.md`).
    @Published private(set) var autoRunning = false
    /// What Auto is doing now ("Reading the light"), while it runs.
    @Published private(set) var autoStage: String?
    /// What the last Auto read and set, for its details sheet.
    @Published private(set) var autoReport: AutoReport?

    struct AutoReport {
        let seconds: Double
        /// The light and content read, strongest first, with confidence 0…1.
        let scene: [(name: String, weight: Double)]
        let changes: [AutoAdjust.Change]
        /// Why: one line per decision.
        let notes: [String]
        /// False when the edit changed while Auto worked and its values weren't applied.
        let applied: Bool
    }
    /// The edit before the last Auto and what Auto made of it: while the settings are still
    /// Auto's, the button undoes it; once anything changes, it solves again.
    private var autoUndo: (before: EditSettings, after: EditSettings)?
    var canUndoAuto: Bool { autoUndo?.after == settings }

    /// Auto, or Undo Auto right after it.
    func auto() {
        if canUndoAuto, let before = autoUndo?.before {
            Haptics.reset()
            settings = before
            autoUndo = nil
            return
        }
        guard !autoRunning, phase == .ready, let source else { return }
        autoRunning = true
        guard let reading else { return }
        // Auto's scene and the masks (for the regions, A5) come from the shared reading, primed
        // in the background since the editor opened: with both measured, only the solve and
        // the regions are left.
        let before = settings, name = self.name
        let finding = masksFound()
        autoStage = "Starting"  // until the solve's first stage, a moment
        // Stages arrive from Auto's thread; only while it's still running.
        let progress: AutoAdjust.Progress = { stage in
            Task { @MainActor [weak self] in if self?.autoRunning == true { self?.autoStage = stage } }
        }
        Task {
            let t0 = Date()
            let solved = await Background.editor {
                Result { () throws -> AutoAdjust.Result in
                    progress("Analyzing…")
                    let scene = try reading.autoScene
                    return scene.solve(targets: AutoTuning.targets.adjusted(for: scene.classes), settings: before,
                                       progress: progress)
                }
            }
            if case .finding = masks { autoStage = "Finding masks" }
            let found = await finding?.value
            // The regions measure the sky in Auto's picture: a small render, kept off the main thread.
            let result = await Background.editor {
                solved.map { r in found.map { r.withRegions($0, progress: progress) } ?? r }
            }
            autoRunning = false
            autoStage = nil
            let seconds = Date().timeIntervalSince(t0)
            switch result {
            case .success(let result):
                let report = { (applied: Bool) in
                    AutoReport(seconds: seconds,
                               scene: result.classes.filter { $0.value >= 0.05 }.sorted { $0.value > $1.value }
                                   .map { ($0.key.rawValue.capitalized, $0.value) },
                               changes: AutoAdjust.changes(from: before, to: result.settings,
                                                          asShot: (source.asShotTemperature, source.asShotTint)),
                               notes: result.notes, applied: applied)
                }
                // A slider moved while Auto worked: keep the change rather than overwrite it.
                guard settings == before else {
                    autoReport = report(false)
                    log(String(format: "Edit %@: Auto (%.2f s) not applied: the edit changed meanwhile", name, seconds))
                    return
                }
                autoReport = report(true)
                Haptics.success()
                settings = result.settings
                autoUndo = (before, result.settings)
                log(String(format: "Edit %@: Auto in %.2f s: %@", name, seconds, result.notes.joined(separator: "; ")))
            case .failure(let error):
                Haptics.warning()
                say("Auto didn't work on this photo.", .error)
                log("Edit \(name): Auto failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Film

    /// Imported `.cube` tables: custom stocks.
    @Published private(set) var customLooks: [CustomLookRef] = CustomLooks.shared.list()

    /// Imports a `.cube` file (from the file picker) and uses it as a custom stock.
    func importStock(from url: URL) {
        if let ref = importCube(url) { settings = StockChoice.custom(ref).applied(to: settings) }
    }

    private func importCube(_ url: URL) -> CustomLookRef? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let ref = try CustomLooks.shared.importCube(from: url)
            customLooksChanged()
            clearMessage(about: .importStock)
            log("Imported look \(ref.name) (\(ref.id))")
            return ref
        } catch {
            say("Couldn't import \(url.lastPathComponent): \(error.localizedDescription)", .error, about: .importStock)
            return nil
        }
    }

    func removeLook(_ ref: CustomLookRef) {
        CustomLooks.shared.remove(ref.id)
        customLooksChanged()
        if settings.look == ref { settings.look = nil }
    }

    private func customLooksChanged() {
        customLooks = CustomLooks.shared.list()
        thumbnailsFor = nil
        scheduleThumbnails()
    }

    /// The Stock tool's pictures: this photo through each stock (`StockChoice.id`), small, with
    /// the edit's other settings. Made when the tool is open and the sliders are still.
    @Published private(set) var stockThumbnails: [String: UIImage] = [:]
    /// The settings (stock aside) the thumbnails were made with.
    private var thumbnailsFor: EditSettings?
    private var thumbnailTask: Task<Void, Never>?

    private func scheduleThumbnails() {
        guard tool == .stock, !dragging, phase == .ready, let source else { return }
        // The stock aside: what every thumbnail shares. Intensity stays, since a stock picked
        // keeps it: each thumbnail is what tapping it gives.
        var key = settings
        (key.stock, key.look) = (StockLibrary.standardID, nil)
        guard key != thumbnailsFor else { return }
        let choices = StockLibrary.all.map { StockChoice.stock($0.id) } + customLooks.map { StockChoice.custom($0) }
        // The first set at once; later ones wait for the sliders to settle.
        let settle = stockThumbnails.isEmpty ? nil : Duration.milliseconds(300)
        let cache = self.cache
        thumbnailTask?.cancel()
        thumbnailTask = Task { [weak self] in
            if let settle { try? await Task.sleep(for: settle) }
            guard !Task.isCancelled else { return }
            let started = Date()
            let images = await Background.editor {
                cache.thumbnailLight(source, settings: key, longEdge: 200)
                    .map { Self.thumbnails($0, source: source, settings: key, choices: choices) } ?? [:]
            }
            guard let self, !Task.isCancelled else { return }
            thumbnailsFor = key
            stockThumbnails = images
            log(String(format: "Edit %@: %d stock thumbnails in %.2f s", name, images.count, Date().timeIntervalSince(started)))
            primeReading()
        }
    }

    /// The small light (`DecodeCache.thumbnailLight`) finished through each choice, side by side
    /// (no masks or local tone: too small to matter). Blocking.
    nonisolated private static func thumbnails(_ light: CIImage, source: EditRenderer.Source, settings s: EditSettings,
                                               choices: [StockChoice]) -> [String: UIImage] {
        let images = UnsafeMutableBufferPointer<CGImage?>.allocate(capacity: choices.count)
        images.initialize(repeating: nil)
        defer { images.deallocate() }
        DispatchQueue.concurrentPerform(iterations: choices.count) { i in
            images[i] = EditRenderer.cgImage(EditRenderer.finish(light, settings: choices[i].applied(to: s),
                                                                 noiseISO: source.noiseISO))
        }
        var out: [String: UIImage] = [:]
        for (choice, cg) in zip(choices, images) {
            if let cg { out[choice.id] = UIImage(cgImage: cg) }
        }
        return out
    }

    /// The edit uses an imported look this device doesn't have (removed, or imported elsewhere).
    var customLookMissing: Bool {
        guard let ref = settings.look else { return false }
        return !customLooks.contains(ref)
    }

    // MARK: Crop

    /// The crop's aspect: Original (the photo's own) until another is picked.
    @Published var aspect = CropAspect.original
    /// Fixed aspects run portrait (taller than wide) when true.
    @Published var cropPortrait = false

    /// Picks an aspect and fits the largest crop of it, centred, in the picture as it shows.
    func setAspect(_ a: CropAspect) {
        if a != aspect { Haptics.selection() }
        aspect = a
        guard let source else { return }
        let size = settings.orientedSize(source.size)
        guard let ratio = cropRatio(a, imageSize: size) else { return }
        // Normalized width / height that gives `ratio` in pixels.
        let n = ratio * Double(size.height / size.width)
        let (w, h) = n >= 1 ? (1.0, 1 / n) : (n, 1.0)
        settings.shownCrop = EditSettings.Crop(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    /// A quarter turn anticlockwise. The crop turns with the picture, so a fixed aspect swaps
    /// between portrait and landscape.
    func rotateLeft() {
        Haptics.tick()
        settings.rotateLeft()
        if aspect.ratio != nil, aspect != .square { cropPortrait.toggle() }
    }

    /// Flips the picture left to right as it shows.
    func mirror() {
        Haptics.tick()
        settings.mirrorShown()
    }

    /// `aspect` and `cropPortrait` worked out from the crop: on opening, and whenever the crop
    /// or rotation is replaced at once (Reset, Undo Changes), so a locked aspect never runs
    /// against the crop it locks.
    private func syncAspect() {
        guard let source else { return }
        // Aspects are of the picture as it shows (on its side when rotated).
        let shown = settings.orientedSize(source.size)
        cropPortrait = shown.height > shown.width
        aspect = Self.aspect(of: settings.shownCrop, imageSize: shown, portrait: &cropPortrait)
    }

    /// The aspect a crop was made at (within rounding), setting `portrait` to match: Original
    /// for no crop, free if none fits.
    private static func aspect(of crop: EditSettings.Crop, imageSize: CGSize, portrait: inout Bool) -> CropAspect {
        guard imageSize.width > 0, imageSize.height > 0, crop.width > 0, crop.height > 0 else { return .original }
        let ratio = crop.width * imageSize.width / (crop.height * imageSize.height)
        func near(_ a: Double, _ b: Double) -> Bool { abs(a / b - 1) < 0.01 }
        if near(ratio, imageSize.width / imageSize.height) { return .original }
        for a in CropAspect.allCases {
            guard let r = a.ratio else { continue }
            if near(ratio, r) { portrait = false; return a }
            if near(ratio, 1 / r) { portrait = true; return a }
        }
        return .free
    }

    /// Pixel width / height for an aspect, nil for free.
    private func cropRatio(_ a: CropAspect, imageSize: CGSize) -> Double? {
        if a == .original { return Double(imageSize.width / imageSize.height) }
        guard let r = a.ratio else { return nil }
        return cropPortrait ? 1 / r : r
    }

    /// Normalized width / height the crop frame keeps while dragging, nil for free.
    func cropAspect(imageSize: CGSize) -> Double? {
        guard imageSize.height > 0, let r = cropRatio(aspect, imageSize: imageSize) else { return nil }
        return r * Double(imageSize.height / imageSize.width)
    }

    // MARK: Reading

    /// After the first paint (the preview, and the Stock tool's thumbnails if it's open):
    /// measures the rest of the photo in the background, so Masks and Auto find it ready.
    /// Skipped in Low Power Mode (each piece is still measured when first needed).
    private func primeReading() {
        guard !primed, let reading else { return }
        primed = true
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let name = self.name
        Task {
            let t0 = Date()
            await Background.prime {
                reading.prime([.analysis, .faces, .people, .subject, .scene])
                reading.prime([.masks, .autoScene])
            }
            log(String(format: "Edit %@: photo read in the background in %.2f s: %@", name, Date().timeIntervalSince(t0),
                       reading.timings))
        }
    }

    // MARK: Masks

    /// Measures people (Vision) and the scene (Core ML) once per photo, in the background.
    func findMasks() { _ = masksFound() }

    /// The masks being found (or found): started on first use, shared by the Masks tool and Auto.
    private var masksTask: Task<EditMasks?, Never>?

    private func masksFound() -> Task<EditMasks?, Never>? {
        if let masksTask { return masksTask }
        guard let reading else { return nil }
        masks = .finding
        let name = self.name
        let task = Task { () -> EditMasks? in
            let t0 = Date()
            // On the concurrent queue: the reading may already be measuring them (`primeReading`),
            // and waiting for it mustn't hold up the editor's RAW queue (zoomed renders).
            let measured = await Background.editor { Result { try reading.masks } }
            guard case .success(let result) = measured else {
                if case .failure(let error) = measured {
                    masks = .failed(error.localizedDescription)
                    log("Edit \(name): masks failed: \(error.localizedDescription)")
                }
                // A zoomed render waiting for them goes ahead (measuring them itself).
                if detailWaiting { scheduleDetail() }
                return nil
            }
            masks = .found(result)
            // Land on a mask this photo has.
            if !availableTargets.contains(maskTarget), let first = availableTargets.first { maskTarget = first }
            let cover = MaskRegion.allCases
                .map { String(format: "%@ %.0f%%", $0.rawValue, (result.coverage($0) ?? 0) * 100) }
                .joined(separator: ", ")
            log(String(format: "Edit %@: masks in %.2f s: %@%@", name, Date().timeIntervalSince(t0), cover,
                       result.sceneError.map { " (scene masks failed: \($0))" } ?? ""))
            log("Edit \(name): mask timings: \(result.timings)")
            pictureChanged()
            return result
        }
        masksTask = task
        return task
    }

    /// Whether any of the target's regions (for People, or a face) was found in this photo.
    func isAvailable(_ target: MaskTarget) -> Bool {
        if target == .people, hasFaces { return true }
        return target.regions.contains { masks.masks?.has($0) ?? false }
    }

    var hasFaces: Bool { !(masks.masks?.faces?.faces.isEmpty ?? true) }

    /// Whether the edit adjusts anything in the target.
    func isAdjusted(_ target: MaskTarget) -> Bool {
        target.regions.contains { !settings[$0].isIdentity } || (target == .people && settings.usesFaces)
    }

    /// The chips the Masks tool shows: the masks found in this photo, and any the edit already
    /// adjusts (so they can be undone). None until the masks are found.
    var availableTargets: [MaskTarget] {
        guard masks.masks != nil else { return [] }
        return MaskTarget.allCases.filter { isAvailable($0) || isAdjusted($0) }
    }

    // MARK: Zoom

    private static let wholePicture = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// The part of the picture on screen (normalized); the scopes measure only this.
    private var visible = EditorModel.wholePicture
    private var detailTask: Task<Void, Never>?
    private var detailGeneration = 0
    /// The detail render wanted now, readable from the render queue.
    private let latestDetail = LatestGeneration()
    /// Holds the decode around the zoomed area, so a change that leaves the decode alone (a
    /// stock, most sliders) only runs the finish again.
    private let zoomedRender = ZoomedRender()

    func setVisibleRect(_ rect: CGRect) {
        guard rect != visible else { return }
        visible = rect
        let isZoomed = rect.width < 0.95 || rect.height < 0.95
        if isZoomed != zoomed { zoomed = isZoomed }
        requestRender()
        scheduleDetail()
    }

    /// The picture's content changed: the sharp zoomed area is stale.
    private func pictureChanged() {
        detailGeneration += 1
        latestDetail.set(detailGeneration)
        detailTask?.cancel()
        detail = nil
        requestRender()
        // A tap (a stock, Auto, Undo): at once. Drags wait for the release (`setDragging`).
        scheduleDetail(settle: .zero)
        scheduleThumbnails()
    }

    /// Once zoom and pan have been still for `settle`, renders the visible area from the
    /// full-resolution RAW (`ZoomedRender`: only around that area, held for the next change).
    private func scheduleDetail(settle: Duration = .milliseconds(250)) {
        detailTask?.cancel()
        detailWaiting = false
        let wantsDetail = visible.width < 0.85 || visible.height < 0.85
        guard wantsDetail, showsEditAsSaved, let source else { return }
        detailGeneration += 1
        latestDetail.set(detailGeneration)
        let generation = detailGeneration
        let region = visible, s = settings
        detailTask = Task { [weak self] in
            if settle > .zero { try? await Task.sleep(for: settle) }
            guard let self, !Task.isCancelled, !self.dragging, generation == self.detailGeneration else { return }
            let analysis = self.analysis, masks = self.masks.masks, zoom = self.scopeZoom
            // Measured by the preview's render, or by the masks being found: wait for them
            // rather than measure again on the queue every zoomed render shares (seconds).
            let masksFinding = if case .finding = self.masks { true } else { false }
            guard Self.analysisFits(analysis, s), !(masksFinding && s.needsMasks) else {
                self.detailWaiting = true
                return
            }
            let latest = self.latestDetail, zoomed = self.zoomedRender
            latest.set(generation)
            // One full-resolution decode at a time (they're large), skipping any that went stale
            // while waiting their turn.
            let rendered = await Background.editorRAW { () -> (image: CGImage, rect: CGRect, traces: (CGImage?, CGImage?)?)? in
                guard latest.get() == generation else { return nil }
                return Self.renderDetail(source, settings: s, region: region, analysis: analysis, masks: masks,
                                         scopeZoom: zoom, with: zoomed)
            }
            guard !Task.isCancelled, generation == self.detailGeneration, let rendered else { return }
            self.detail = (UIImage(cgImage: rendered.image), rendered.rect)
            // Scopes from the full-resolution pixels on screen, while the view stays put.
            if region == self.visible, zoom == self.scopeZoom, let traces = rendered.traces {
                scopes.set(vector: traces.0, waveform: traces.1)
            }
        }
    }

    /// The zoomed render is waiting for the analysis or masks: the preview's next render
    /// (`renderLoop`) or the masks arriving (`masksFound`) schedule it again.
    private var detailWaiting = false

    /// The analysis does for `s`: measured from the same decode, or not needed.
    nonisolated private static func analysisFits(_ analysis: EditAnalysis?, _ s: EditSettings) -> Bool {
        analysis?.matches(s) ?? !EditAnalysis.isNeeded(for: s)
    }

    /// The `region` (normalized in the finished picture) at about 1600 px on its long side, or
    /// full resolution if that's less. Returns the rect actually rendered (pixel-rounded).
    nonisolated private static func renderDetail(_ source: EditRenderer.Source, settings s: EditSettings,
                                                 region: CGRect, analysis: EditAnalysis?, masks: EditMasks?,
                                                 scopeZoom: Double, with zoomed: ZoomedRender)
        -> (image: CGImage, rect: CGRect, traces: (CGImage?, CGImage?)?)? {
        let full = s.finishedSize(of: source.size)
        let regionLong = max(region.width * full.width, region.height * full.height)
        let scale = min(1, 1600 / max(regionLong, 1))
        guard let (finished, px) = try? zoomed.render(source, settings: s, scale: scale, region: region,
                                                      analysis: analysis, masks: masks)
        else { return nil }
        let e = finished.extent
        guard px.width >= 1, px.height >= 1, let cg = EditRenderer.cgImage(finished.cropped(to: px)) else { return nil }
        // Scopes read the rendered pixels rather than running the chain again.
        let scopes = Scopes.measure(CIImage(cgImage: cg), zoom: scopeZoom)
        return (cg, px.normalized(in: e), scopes.map { ($0.vectorImage(), $0.waveformImage()) })
    }

    // MARK: Rendering

    private func requestRender() {
        guard phase == .ready || phase == .saving, source != nil else { return }
        pending = true
        guard !rendering else { return }
        rendering = true
        Task { await renderLoop() }
    }

    private func renderLoop() async {
        while pending, let source {
            pending = false
            // Before: Standard with no edits, in the current crop.
            var s = showingOriginal ? settings.before : settings
            if tool == .crop { s.crop = .full }
            let allowDecode = !dragging
            let zoom = scopeZoom
            let cache = self.cache
            let region = tool == .crop ? Self.wholePicture : visible
            let masks = self.masks.masks, overlay = self.overlay
            // While a slider drags: the interactive shortcuts (and no decode); the exact picture
            // follows on release.
            let quality: EditRenderer.Quality = allowDecode ? .exact : .interactive
            let result = await Background.editor {
                cache.render(source, settings: s, quality: quality, allowDecode: allowDecode, scopeZoom: zoom,
                             scopeRegion: region, masks: masks, overlay: overlay)
            }
            if let result {
                // First paint done: with the Stock tool open, its thumbnails come next.
                if tool != .stock { primeReading() }
                analysis = result.analysis
                // Same picture (only the scopes moved, e.g. panning): keep the image view as is.
                if preview?.cgImage !== result.image { preview = UIImage(cgImage: result.image) }
                scopes.set(vector: result.vectorTrace, waveform: result.waveformTrace)
                // The zoomed render was waiting for this picture's measurements.
                if detailWaiting, Self.analysisFits(result.analysis, settings) {
                    detailWaiting = false
                    scheduleDetail()
                }
            }
        }
        rendering = false
    }

    // MARK: Noise

    /// Starting noise reduction for this photo (nil: no controls, e.g. a DNG).
    var tunedNoise: EditSettings.Noise? { source?.tunedNoise }

    // MARK: Saving

    // MARK: Autosave (library keepers)

    /// A library keeper's recipe saves itself a moment after each change, and on close: there's
    /// no Save button (docs/KEEPERS-LIBRARY-PLAN.md, "Editing, drafts and variants").
    var autosaves: Bool { if case .library = target { return true } else { return false } }
    /// A recipe from a newer Keepers: shown, never written.
    private(set) var readOnly = false
    private var loadingSettings = false
    private var autosaveTask: Task<Void, Never>?
    /// Fetching the original from Google Drive while opening (0…1); nil otherwise.
    @Published private(set) var downloadProgress: Double?
    /// The variant being edited (resolved from the target when it named the main one).
    private var libraryVariant: UUID?
    private var unsaved = false

    /// The variant's name, shown with the keeper's.
    @Published private(set) var variantName: String?

    /// The variant changed or was deleted on another device while open here: the bar asks what
    /// to do, and autosave waits for the answer.
    enum Conflict: Equatable {
        case changed(device: String, theirs: EditSettings)
        case deleted
    }
    @Published private(set) var conflict: Conflict?
    private var remoteWatch: AnyCancellable?

    private func watchOtherDevices(key: String) {
        // Only syncs that touched this keeper.
        remoteWatch = AppLibrary.shared.$remoteChanges
            .dropFirst()
            .filter { $0.keys.contains(key) }
            .sink { [weak self] changes in
                MainActor.assumeIsolated { self?.otherDevicesChanged(changes, key: key) }
            }
    }

    private func otherDevicesChanged(_ changes: AppLibrary.RemoteChanges, key: String) {
        guard !readOnly, conflict == nil, let id = libraryVariant else { return }
        Task {
            guard let library = AppLibrary.shared.library else { return }
            let variant = await library.variant(id, of: key)
            guard libraryVariant == id, conflict == nil else { return }
            if variant == nil || variant?.deleted == true {
                if await library.item(key) != nil { conflict = .deleted }
            } else if let variant, changes.variants.contains(VariantRef(key: key, id: id)),
                      variant.modified.device.id != library.device.id, variant.settings != settings {
                conflict = .changed(device: variant.modified.device.name, theirs: variant.settings)
            }
            if conflict != nil { autosaveTask?.cancel() }
        }
    }

    /// Changed elsewhere: show their recipe (yours is dropped).
    func loadTheirs() {
        guard case .changed(_, let theirs) = conflict else { return }
        conflict = nil
        unsaved = false
        opened = theirs
        loadingSettings = true
        settings = theirs
        loadingSettings = false
        syncAspect()
        if theirs.needsMasks { findMasks() }
        requestRender()
    }

    /// Changed elsewhere: save yours as the newest, so it wins everywhere.
    func keepMine() {
        guard case .changed = conflict else { return }
        conflict = nil
        unsaved = true
        Task { await writeVariant() }
    }

    /// Deleted elsewhere: keep this recipe as a new variant of the keeper.
    func keepAsNewVariant() {
        guard conflict == .deleted, case .library(let key, _) = target else { return }
        conflict = nil
        Task {
            guard let library = AppLibrary.shared.library else { return }
            do {
                let name = await library.defaultVariantName(for: settings, of: key)
                let variant = try await library.createVariant(of: key, name: name, settings: settings)
                libraryVariant = variant.id
                variantName = variant.name
                unsaved = false
                AppLibrary.shared.changed()
            } catch {
                say("Couldn't keep it: \(error.localizedDescription)", .error)
            }
        }
    }

    /// Duplicate as variant: saves this one, then carries on editing a copy of it.
    func duplicateAsVariant() {
        guard autosaves, !readOnly, conflict == nil, case .library(let key, _) = target, let id = libraryVariant else { return }
        autosaveTask?.cancel()
        Task {
            guard let library = AppLibrary.shared.library else { return }
            guard await writeVariant() else { return }
            if let picture = await pictureAsSaved() {
                await storePreview(picture, of: id, key: key, library: library)
            }
            do {
                let copy = try await library.duplicateVariant(id, of: key)
                libraryVariant = copy.id
                variantName = copy.name
                AppLibrary.shared.changed()
                say("Now editing “\(copy.name)”")
            } catch {
                say("Couldn't duplicate: \(error.localizedDescription)", .error)
            }
        }
    }

    /// The edit as saved, for the variant's preview: its recipe now, at exact quality, cropped,
    /// with no mask tint. Usually the picture on screen, from the render cache; otherwise
    /// (closed in Crop, holding Before, a tint, a render not finished) rendered now.
    private func pictureAsSaved() async -> (image: CGImage, settings: EditSettings)? {
        guard let source else { return nil }
        let s = settings, masks = self.masks.masks, cache = self.cache, whole = Self.wholePicture
        let result = await Background.editor {
            cache.render(source, settings: s, quality: .exact, allowDecode: true, scopeZoom: 1,
                         scopeRegion: whole, masks: masks, overlay: nil)
        }
        return result.map { ($0.image, s) }
    }

    /// True if stored: not if it couldn't be encoded or written, or the variant has changed
    /// since `picture` (a newer edit's preview is never replaced). `flush` false: the store gets
    /// it with the next `flushOutbox`.
    @discardableResult
    private func storePreview(_ picture: (image: CGImage, settings: EditSettings), of id: UUID, key: String,
                              library: KeepersLibrary, flush: Bool = true) async -> Bool {
        let image = picture.image
        let data = await Background.editor { () -> Data? in LibraryKeeping.heic(image) }
        guard let data else { return false }
        let stored = try? await library.storePreview(data, for: VariantRef(key: key, id: id), version: LibraryCoding.hash(picture.settings),
                                                     flush: flush, onlyIfCurrent: true)
        return stored ?? false
    }

    /// The picture on screen is the edit as saved: not the uncropped Crop view, Before, or a
    /// mask tint.
    private var showsEditAsSaved: Bool { tool != .crop && !showingOriginal && overlay == nil }

    private func scheduleAutosave() {
        guard autosaves, !readOnly, !loadingSettings, phase == .ready, conflict == nil else { return }
        unsaved = true
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.writeVariant()
        }
    }

    /// `flush` false: written on this iPhone, and sent to the store later (`flushOutbox`).
    /// False if it couldn't be written (the edit is still unsaved).
    @discardableResult
    private func writeVariant(flush: Bool = true) async -> Bool {
        guard unsaved else { return true }
        guard conflict == nil, case .library(let key, _) = target, let id = libraryVariant,
              let library = AppLibrary.shared.library else { return false }
        unsaved = false
        do {
            try await library.updateVariant(id, of: key, settings: settings, flush: flush)
            return true
        } catch {
            unsaved = true
            say("Couldn't save the edit: \(error.localizedDescription)", .error)
            return false
        }
    }

    /// Until `finish`: the library holds its background work back (`AppLibrary.editorOpened`).
    private var holdingLibrary = true

    private func releaseLibrary() {
        guard holdingLibrary else { return }
        holdingLibrary = false
        AppLibrary.shared.editorClosed()
    }

    /// Closing: saves any change still waiting, and stores the edit as saved (`pictureAsSaved`)
    /// as the variant's preview. Then the library's background work carries on.
    ///
    /// The Library shows the edit at once: the recipe is written on this iPhone first (Google
    /// Drive gets it afterwards, with the preview), and the editor's picture stands in for
    /// the preview until its file is written (`LibraryImageLoader.showJustEdited`). No other
    /// previews render until it is (`AppLibrary.catchUpPreviews`).
    func finish() async {
        defer {
            releaseLibrary()
            AppLibrary.shared.catchUpPreviews()
        }
        autosaveTask?.cancel()
        guard autosaves, !readOnly, case .library(let key, _) = target, let id = libraryVariant,
              let library = AppLibrary.shared.library else { return }
        remoteWatch = nil
        // Closed with the bar still up: nothing is written (the other device's edit stands).
        guard conflict == nil else { return }
        guard unsaved || hasChanges else { return }
        // Not saved: it says so, and the Library keeps showing the edit as it was.
        guard await writeVariant(flush: false) else { return }
        guard let picture = await pictureAsSaved(), let variant = await library.variant(id, of: key),
              variant.settings == picture.settings else {
            AppLibrary.shared.changed()
            Task { await library.flushOutbox() }
            return
        }
        LibraryImageLoader.showJustEdited(picture.image, for: variant)
        AppLibrary.shared.changed()
        AppLibrary.shared.storingPreview()
        releaseLibrary()
        // Not stored (it couldn't be encoded or written, or the variant changed since): the
        // picture goes on standing in until a newer preview is, or memory runs short.
        if await storePreview(picture, of: id, key: key, library: library, flush: false) {
            LibraryImageLoader.dropJustEdited(variant)
            AppLibrary.shared.changed()   // its file is a new version
        }
        AppLibrary.shared.previewStored()
        // Without this model: it's freed while the network takes its time.
        Task { await library.flushOutbox() }
    }

    /// Renders the full-size photo and saves it as a Photos edit. Returns true when saved.
    func save() async -> Bool {
        guard let session, let source else { return false }
        phase = .saving
        let s = settings, analysis = self.analysis, masks = self.masks.masks
        let started = Date()
        var stageStart = started
        func stage(_ text: String) {
            let now = Date()
            if let previous = saveStage { log(String(format: "Edit %@: %@ took %.1f s", name, previous.text, now.timeIntervalSince(stageStart))) }
            stageStart = now
            saveStage = (text, now)
        }
        defer { saveStage = nil }
        do {
            stage("Preparing")
            let edit = try PhotoEditor.prepare(session, settings: s)
            stage(edit.heic ? "Rendering full-size HEIC" : "Rendering full-size JPEG (Photos won't take HEIC)")
            let rendered = await Background.editorRAW { () -> Result<Int, Error> in
                Result {
                    if edit.heic {
                        try EditRenderer.writeHEIC(source, settings: s, analysis: analysis, masks: masks, to: edit.url)
                    } else {
                        try EditRenderer.writeJPEG(source, settings: s, analysis: analysis, masks: masks, to: edit.url)
                    }
                    return (try? edit.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                }
            }
            let bytes = try rendered.get()
            log(String(format: "Edit %@: rendered %.1f MB", name, Double(bytes) / 1e6))
            stage("Saving to Photos")
            try await PhotoEditor.commit(session, edit)
            stage("Done")
            Haptics.success()
            log(String(format: "Edit %@: saved in %.1f s", name, Date().timeIntervalSince(started)))
            return true
        } catch {
            log("Edit \(name): save failed at \(saveStage?.text ?? "?"): \(error.localizedDescription)")
            phase = .ready
            say("Couldn't save: \(error.localizedDescription)", .error)
            return false
        }
    }

    /// Undoes all edits in Photos (back to the saved RAW+JPEG).
    func revertInPhotos() async -> Bool {
        guard let session else { return false }
        do {
            try await PhotoEditor.revert(session)
            return true
        } catch {
            say("Couldn't revert: \(error.localizedDescription)", .error)
            return false
        }
    }
}

/// What the editor opens: a photo in Photos, or one variant of a Keepers library keeper.
enum EditTarget: Hashable {
    case photos(assetID: String)
    /// `variant` nil: the keeper's main variant.
    case library(key: String, variant: UUID?)
}

enum EditorError: LocalizedError {
    case notInLibrary, originalMissing
    var errorDescription: String? {
        switch self {
        case .notInLibrary: return "This photo isn't in the Keepers Library any more."
        case .originalMissing: return "Its original isn't on this iPhone."
        }
    }
}

/// A generation number shared with a background queue.
final class LatestGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func set(_ v: Int) { lock.withLock { value = v } }
    func get() -> Int { lock.withLock { value } }
}

enum CropAspect: String, CaseIterable, Identifiable {
    case free, original, square, fourFive, threeTwo, sixteenNine
    var id: String { rawValue }
    var label: String {
        switch self {
        case .free: return "Free"
        case .original: return "Original"
        case .square: return "1:1"
        case .fourFive: return "4:5"
        case .threeTwo: return "3:2"
        case .sixteenNine: return "16:9"
        }
    }
    /// Long side / short side; nil for free and original.
    var ratio: Double? {
        switch self {
        case .free, .original: return nil
        case .square: return 1
        case .fourFive: return 5.0 / 4
        case .threeTwo: return 1.5
        case .sixteenNine: return 16.0 / 9
        }
    }
}

/// The cached preview decode (at `EditAnalysis.decodeLongEdge`, so the analysis can be measured
/// from it) and the last rendered picture. The model's render loop runs one render at a time;
/// the lock keeps that true if anything else ever calls in.
private final class DecodeCache: @unchecked Sendable {
    struct Result {
        let image: CGImage
        let vectorTrace: CGImage?
        let waveformTrace: CGImage?
        let analysis: EditAnalysis?
    }

    /// The photo's shared reading: its decode serves any settings that decode the same.
    var reading: PhotoReading? {
        get { lock.withLock { _reading } }
        set { lock.withLock { _reading = newValue } }
    }
    private var _reading: PhotoReading?
    private var decoded: CIImage?
    private var decodedWith: EditSettings?
    /// Measured from `decoded` when first needed.
    private var analysis: EditAnalysis?
    /// What a picture depends on besides the decode. A picture with the same key is reused when
    /// only the scope region or zoom changed (panning, zooming).
    private struct Key: Equatable {
        let settings: EditSettings
        /// An interactive picture is never reused as the exact one.
        let quality: EditRenderer.Quality
        let overlay: MaskTarget?
        let hasMasks: Bool
    }
    /// The last two pictures, newest first: with and without a mask tint, so Show Mask toggled
    /// back and forth costs one render, not two.
    private var recent: [(key: Key, image: CGImage, measured: CIImage)] = []
    private let lock = NSLock()

    /// Decodes for `s` if the held decode doesn't do for it (and `allowDecode`, or there's none).
    /// Call with the lock held.
    private func decodeIfNeeded(_ source: EditRenderer.Source, settings s: EditSettings, allowDecode: Bool) -> Bool {
        let needsDecode = decodedWith.map { !$0.sameDecode(as: s) } ?? true
        guard needsDecode, allowDecode || decoded == nil else { return decoded != nil }
        if let reading = _reading, reading.settings.sameDecode(as: s), let image = try? reading.decoded {
            // Already held in memory; measured by (and for) everyone sharing the reading.
            decoded = image
            decodedWith = reading.settings
            analysis = nil
            recent = []
            return true
        }
        guard let image = try? EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge)),
              // Rendered into memory once, so later passes don't re-decode the RAW.
              let cg = EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBAh,
                                                          colorSpace: EditRenderer.linearSRGB)
        else { return false }
        decoded = CIImage(cgImage: cg)
        decodedWith = s
        analysis = nil
        recent = []
        return true
    }

    /// The held decode as `s`'s light, shrunk to `longEdge` and rendered into memory: for the
    /// Stock tool's thumbnails, so they don't decode the RAW again. Decodes first if nothing has.
    func thumbnailLight(_ source: EditRenderer.Source, settings s: EditSettings, longEdge: CGFloat) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        guard decodeIfNeeded(source, settings: s, allowDecode: false), let decoded, let decodedWith else { return nil }
        let light = decodedWith.sameDecode(as: s)
            ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
        let k = longEdge / max(light.extent.width, light.extent.height)
        let small = light.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        guard let cg = EditRenderer.context.createCGImage(small, from: small.extent.integral, format: .RGBAh,
                                                          colorSpace: EditRenderer.linearSRGB) else { return nil }
        return CIImage(cgImage: cg)
    }

    func render(_ source: EditRenderer.Source, settings s: EditSettings, quality: EditRenderer.Quality,
                allowDecode: Bool, scopeZoom: Double, scopeRegion r: CGRect, masks: EditMasks?,
                overlay: MaskTarget?) -> Result? {
        lock.lock()
        defer { lock.unlock() }
        guard decodeIfNeeded(source, settings: s, allowDecode: allowDecode), let decoded, let decodedWith else { return nil }

        let picture: (image: CGImage, measured: CIImage)
        let key = Key(settings: s, quality: quality, overlay: overlay, hasMasks: masks != nil)
        if let hit = recent.first(where: { $0.key == key }) {
            picture = (hit.image, hit.measured)
        } else {
            if analysis == nil, EditAnalysis.isNeeded(for: s) {
                if let reading = _reading, reading.settings.sameDecode(as: decodedWith) {
                    analysis = try? reading.analysis
                }
                analysis = analysis ?? EditAnalysis.analyze(decoded: decoded, settings: decodedWith)
            }
            let base = decodedWith.sameDecode(as: s)
                ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
            let (finished, guide) = EditRenderer.$quality.withValue(quality) {
                EditRenderer.finishWithGuide(base, settings: s, analysis: analysis, masks: masks,
                                             noiseISO: source.noiseISO, keepGuide: overlay != nil)
            }
            var shown = finished
            if let overlay, let masks, let tint = overlay.tint(masks, guide: guide) {
                // Straightened and cropped like the picture so it lines up.
                shown = EditRenderer.geometry(tint, settings: s).composited(over: finished)
            }
            guard let image = EditRenderer.cgImage(shown) else { return nil }
            // Scopes read the rendered picture, not a second pass through the chain, unless it
            // carries the mask tint.
            picture = (image, overlay != nil ? finished : CIImage(cgImage: image))
            recent = [(key, picture.image, picture.measured)] + recent.prefix(1)
        }

        // Scopes of what's on screen only, drawn here rather than on the main actor.
        let e = picture.measured.extent
        let visible = r.denormalized(in: e).integral.intersection(e)
        let region = visible.width >= 2 && visible.height >= 2 ? picture.measured.cropped(to: visible) : picture.measured
        let scopes = Scopes.measure(region, zoom: scopeZoom)
        return Result(image: picture.image, vectorTrace: scopes?.vectorImage(), waveformTrace: scopes?.waveformImage(),
                      analysis: analysis)
    }
}

/// What the Masks tool adjusts: People (the person, their skin and faces), or one region.
enum MaskTarget: String, CaseIterable, Identifiable {
    case people = "People", subject = "Subject", background = "Background"
    case sky = "Sky", mountains = "Mountains", greenery = "Greenery", flowers = "Flowers", water = "Water"
    case buildings = "Buildings", walls = "Walls", windows = "Windows", ground = "Ground"
    case vehicles = "Vehicles", animals = "Animals"
    var id: String { rawValue }

    var regions: [MaskRegion] {
        switch self {
        case .people: return [.person, .skin]
        case .subject: return [.subject]
        case .background: return [.background]
        case .sky: return [.sky]
        case .mountains: return [.mountains]
        case .greenery: return [.greenery]
        case .water: return [.water]
        case .buildings: return [.buildings]
        case .ground: return [.ground]
        case .flowers: return [.flowers]
        case .walls: return [.walls]
        case .windows: return [.windows]
        case .vehicles: return [.vehicles]
        case .animals: return [.animals]
        }
    }

    var systemImage: String {
        switch self {
        case .people: return "person.2"
        case .subject: return "viewfinder"
        case .background: return "person.and.background.dotted"
        case .sky: return "cloud.sun"
        case .mountains: return "mountain.2"
        case .greenery: return "leaf"
        case .water: return "drop"
        case .buildings: return "building.2"
        case .ground: return "road.lanes"
        case .flowers: return "camera.macro"
        case .walls: return "square.split.bottomrightquarter"
        case .windows: return "window.casement"
        case .vehicles: return "car"
        case .animals: return "pawprint"
        }
    }

    /// Show Mask: everything outside the target's masks dimmed, so what it covers stands out
    /// whatever its colour; each region's mask tinted over that, straight over the picture
    /// before geometry. People adds each face's parts on top.
    func tint(_ masks: EditMasks, guide: CIImage) -> CIImage? {
        let found = EditRenderer.maskImages(regions, masks: masks, guide: guide)
        let extent = guide.extent
        var layers = found.map { region, mask -> CIImage in
            let c = region.tint
            return EditRenderer.maskOverlay(mask, red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
        // People can have faces with no person or skin mask: their parts still show (undimmed).
        if self == .people, let faces = masks.faces?.overlay(over: extent) { layers.append(faces) }
        var below: CIImage?
        if let first = found.first?.1 {
            let union = found.dropFirst().reduce(first) {
                $0.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $1.1])
            }
            .composited(over: CIImage(color: .black).cropped(to: extent))
            // Black at `outsideDim` where the masks are empty, clear where they're full.
            below = EditRenderer.maskOverlay(union.applyingFilter("CIColorInvert"), red: 0, green: 0, blue: 0,
                                             alpha: Self.outsideDim).cropped(to: extent)
        }
        return layers.reduce(below) { below, layer in below.map { layer.composited(over: $0) } ?? layer }
    }

    /// How dark Show Mask makes the picture outside the mask.
    static let outsideDim = 0.6
}

extension MaskRegion {
    /// Show Mask colour: saturated, and far from what the region usually holds, so it shows
    /// against it (greenery magenta, sky and water orange, ground and buildings cyan). People
    /// are yellow with their skin blue, so the two read apart.
    var tint: (red: Double, green: Double, blue: Double, alpha: Double) {
        switch self {
        case .person: return (1, 0.85, 0.1, 0.5)
        case .skin: return (0.25, 0.5, 1, 0.55)
        case .subject: return (1, 0.25, 0.4, 0.5)
        case .background: return (0.25, 0.55, 1, 0.5)
        case .sky: return (1, 0.5, 0.05, 0.55)
        case .mountains: return (1, 0.85, 0.1, 0.5)
        case .greenery: return (1, 0.15, 0.75, 0.55)
        case .flowers: return (0.15, 1, 0.45, 0.5)
        case .water: return (1, 0.45, 0.05, 0.55)
        case .buildings: return (0.1, 0.9, 1, 0.5)
        case .walls: return (0.35, 0.45, 1, 0.55)
        case .windows: return (1, 0.25, 0.25, 0.55)
        case .ground: return (0.1, 0.85, 1, 0.5)
        case .vehicles: return (0.65, 1, 0.1, 0.5)
        case .animals: return (1, 0.2, 0.9, 0.5)
        }
    }
}

/// The scopes' latest traces (`EditorModel.scopes`), watched only by the scopes.
@MainActor
final class ScopeTraces: ObservableObject {
    /// Both at once: one change, not one each.
    @Published private(set) var current: (vector: CGImage?, waveform: CGImage?) = (nil, nil)

    func set(vector: CGImage?, waveform: CGImage?) { current = (vector, waveform) }
}
