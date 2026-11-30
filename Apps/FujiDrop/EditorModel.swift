import CoreImage
import FujiDropKit
import Photos
import SwiftUI
import UIKit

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

    enum Tool: String, CaseIterable, Identifiable {
        case stock = "Stock", light = "Light", color = "Color", film = "Film", masks = "Masks", noise = "Noise", crop = "Crop"
        var id: String { rawValue }
    }

    /// The tools shown: with the film engine (on, or a film edit) Stock comes first and Film goes;
    /// a classic edit without it keeps Film.
    var tools: [Tool] {
        filmEngine || settings.usesFilm ? [.stock, .light, .color, .masks, .noise, .crop]
            : [.light, .color, .film, .masks, .noise, .crop]
    }
    /// The film engine's developer setting, read when the editor opened.
    private var filmEngine = false

    @Published private(set) var phase = Phase.loading
    @Published var settings = EditSettings() {
        didSet {
            guard settings != oldValue else { return }
            // A tool the edit no longer has (Stock on a classic edit, Film on a film edit): its
            // counterpart.
            if !tools.contains(tool) { tool = tool == .stock ? .film : .stock }
            pictureChanged()
        }
    }
    @Published var tool = Tool.light {
        didSet {
            guard tool != oldValue else { return }
            if tool == .masks { findMasks() }
            if tool == .stock { scheduleThumbnails() }
            // A slider torn down mid-drag may never report the drag's end.
            dragging = false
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
        didSet { if maskTarget != oldValue, showMask { pictureChanged() } }
    }
    /// Tints what the selected mask will change (People: people white, skin warm).
    @Published var showMask = false { didSet { if showMask != oldValue { pictureChanged() } } }

    /// The mask tint shown now, if any.
    private var overlay: MaskTarget? { showMask && tool == .masks ? maskTarget : nil }
    /// Shows the photo before this edit (press and hold the picture).
    @Published var showingOriginal = false { didSet { if showingOriginal != oldValue { pictureChanged() } } }
    /// A full-resolution rendering of the zoomed-in area, drawn over the preview.
    @Published private(set) var detail: (image: UIImage, rect: CGRect)?
    @Published private(set) var preview: UIImage?
    @Published private(set) var vectorTrace: CGImage?
    @Published private(set) var waveformTrace: CGImage?
    @Published var scopeZoom: Double = 1 {
        didSet { if scopeZoom != oldValue { requestRender(); scheduleDetail() } }
    }
    /// White-balance dropper armed: the next tap on the picture sets white balance.
    @Published var pickingNeutral = false
    @Published private(set) var message: String?
    /// What saving is doing now, and since when, for the saving overlay.
    @Published private(set) var saveStage: (text: String, since: Date)?

    let assetID: String
    let name: String
    private(set) var source: EditRenderer.Source?
    private var session: PhotoEditor.Session?
    /// Settings when opened, for Cancel's "discard changes?" and Reset.
    private(set) var opened = EditSettings()
    private let reference: URL?
    private let folder: URL

    /// A slider is being dragged: approximate decode changes instead of decoding.
    private var dragging = false
    private var pending = false
    private var rendering = false
    private let cache = DecodeCache()
    /// The latest measurements, reused for the sharp zoomed-in area.
    private var analysis: EditAnalysis?

    /// - Parameter reference: the camera's JPEG (cached preview), to match brightness on a
    ///   first edit; falls back to the JPEG saved in Photos.
    /// Writes to the app's log (Settings › Log, and the console under "FujiDrop").
    private let log: (String) -> Void

    init(assetID: String, name: String, reference: URL?, log: @escaping (String) -> Void) {
        self.assetID = assetID
        self.name = name
        self.reference = reference
        self.log = log
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Editor", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    var hasChanges: Bool { settings != opened }

    /// Developer setting (Settings › Developer): new edits start on the Standard stock and the
    /// editor opens on the Stock tool (`docs/FILM-PLAN.md`, until M6).
    nonisolated static let filmEngineKey = "filmEngine"
    /// Whether the photo had an edit (from Keepers or elsewhere) when it was opened.
    private(set) var wasEdited = false

    func load() async {
        do {
            let session = try await PhotoEditor.open(assetID: assetID, into: folder)
            self.session = session
            let raw = session.raw, referenceURL = reference
            let engine = UserDefaults.standard.bool(forKey: Self.filmEngineKey)
            filmEngine = engine
            let ready = await Background.raw { () -> Result<(EditRenderer.Source, Double?, Bool), Error> in
                Result {
                    // Warm the film stocks here, off the main thread, before the Stock tool lists them.
                    if engine || session.settings?.usesFilm == true { _ = StockLibrary.all }
                    let source = try EditRenderer.Source(url: raw)
                    // A first edit with the film engine on starts on Standard (if it loaded), at an
                    // exposure from metadata.
                    if engine, session.settings == nil, StockLibrary.standard != nil { return (source, source.filmBaseExposure, true) }
                    // Measured for a first edit, and for one made on a removed burst stack.
                    guard session.settings?.madeOnStack ?? true else { return (source, nil, false) }
                    let cg = referenceURL.flatMap { ImageLoading.thumbnail(at: $0, maxPixelSize: 256) }
                        ?? Self.photosJPEG(session.asset)
                    return (source, cg.map { EditRenderer.baseExposure(source, matching: $0) }, false)
                }
            }
            let (source, base, film) = try ready.get()
            self.source = source
            cropPortrait = source.size.height > source.size.width
            var start = session.settings ?? EditSettings()
            if session.settings == nil {
                if let base { start.baseExposure = base }
                start.noise = source.tunedNoise
                if film { start.stock = StockLibrary.standardID }
            }
            let madeOnStack = start.madeOnStack
            if madeOnStack {
                // Brightness, white balance and noise were set for the stack's DNG: start them
                // again for the RAF, keeping the other sliders.
                if let base { start.baseExposure = base }
                start.temperature = nil
                start.tint = nil
                start.noise = source.tunedNoise
                start.madeOnStack = false
            }
            opened = start
            wasEdited = session.settings != nil || session.hasOtherEdit || session.hasNewerEdit
            if session.hasOtherEdit { message = "Edited in Photos: saving replaces that edit." }
            if session.hasNewerEdit { message = "Edited in a newer Keepers: saving here replaces that edit." }
            if madeOnStack {
                message = (message.map { $0 + " " } ?? "")
                    + "This edit was made on a burst stack, which Keepers no longer keeps: brightness, white balance and noise start again from the single photo."
            }
            aspect = Self.aspect(of: start.crop, imageSize: source.size, portrait: &cropPortrait)
            phase = .ready
            settings = start
            // Picking the stock is an edit's first step.
            tool = tools.first ?? .light
            if start.needsMasks { findMasks() }
            requestRender()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// The JPEG saved alongside the RAW, small, for brightness matching. Blocking.
    nonisolated private static func photosJPEG(_ asset: PHAsset) -> CGImage? {
        guard let photo = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        PHAssetResourceManager.default().writeData(for: photo, toFile: url, options: options) { error in
            ok = error == nil
            done.signal()
        }
        done.wait()
        return ok ? ImageLoading.thumbnail(at: url, maxPixelSize: 256) : nil
    }

    // MARK: Editing

    func setDragging(_ on: Bool) {
        dragging = on
        if !on {
            requestRender()
            scheduleDetail()
            scheduleThumbnails()
        }
    }

    /// Every slider back to its start (brightness match, tuned noise reduction).
    func reset() {
        var s = opened.cleared
        s.noise = tunedNoise
        settings = s
    }

    func undoChanges() { settings = opened }

    /// A tap on the picture with the dropper armed. `point` is normalized in the shown image.
    func pickNeutral(at point: CGPoint) {
        pickingNeutral = false
        guard let source else { return }
        // The shown image is straightened (and cropped unless the crop tool is open); map back
        // to the decoded image.
        let decodedPoint = EditRenderer.decodedPoint(point, settings: settings, size: source.size, cropShown: tool != .crop)
        let current = settings
        message = "Setting white balance…"
        Task {
            let wb = await Background.raw { EditRenderer.neutralWhiteBalance(source, at: decodedPoint, settings: current) }
            if let wb {
                settings.temperature = wb.temperature
                settings.tint = wb.tint
                message = nil
            } else {
                message = "Too dark or too bright there. Tap something light grey or white."
            }
        }
    }

    // MARK: Film

    /// Imported `.cube` tables: looks (Film tool) and custom stocks (Stock tool).
    @Published private(set) var customLooks: [CustomLookRef] = CustomLooks.shared.list()

    /// Imports a `.cube` file (from the file picker) and uses it as a look (classic edits).
    func importLook(from url: URL) {
        if let ref = importCube(url) { settings.look = .imported(ref) }
    }

    /// Imports a `.cube` file and uses it as a custom stock (film edits).
    func importStock(from url: URL) {
        if let ref = importCube(url) { settings = StockChoice.custom(ref).applied(to: settings) }
    }

    private func importCube(_ url: URL) -> CustomLookRef? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let ref = try CustomLooks.shared.importCube(from: url)
            customLooksChanged()
            message = nil
            log("Imported look \(ref.name) (\(ref.id))")
            return ref
        } catch {
            message = "Couldn't import \(url.lastPathComponent): \(error.localizedDescription)"
            return nil
        }
    }

    func removeLook(_ ref: CustomLookRef) {
        CustomLooks.shared.remove(ref.id)
        customLooksChanged()
        if settings.look == .imported(ref) { settings.look = nil }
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
        // The stock and Intensity aside: what every thumbnail shares.
        var key = settings
        (key.stock, key.stockAmount, key.look, key.lookAmount) = (StockLibrary.standardID, 1, nil, 1)
        guard key != thumbnailsFor else { return }
        let choices = StockLibrary.all.map { StockChoice.stock($0.id) } + customLooks.map { StockChoice.custom($0) }
        thumbnailTask?.cancel()
        thumbnailTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let images = await Background.raw { Self.thumbnails(source, settings: key, choices: choices) }
            guard let self, !Task.isCancelled else { return }
            thumbnailsFor = key
            stockThumbnails = images
        }
    }

    /// One small linear decode, finished through each choice (no masks or local tone: too small
    /// to matter). Blocking.
    nonisolated private static func thumbnails(_ source: EditRenderer.Source, settings s: EditSettings,
                                               choices: [StockChoice]) -> [String: UIImage] {
        guard let decoded = try? EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: 200)),
              let still = EditRenderer.context.createCGImage(decoded, from: decoded.extent, format: .RGBAh,
                                                             colorSpace: EditRenderer.linearSRGB) else { return [:] }
        let light = CIImage(cgImage: still)
        var out: [String: UIImage] = [:]
        for choice in choices {
            if let cg = EditRenderer.cgImage(EditRenderer.finish(light, settings: choice.applied(to: s))) {
                out[choice.id] = UIImage(cgImage: cg)
            }
        }
        return out
    }

    /// The edit uses an imported look this device doesn't have (removed, or imported elsewhere).
    var customLookMissing: Bool {
        guard case .imported(let ref) = settings.look else { return false }
        return !customLooks.contains(ref)
    }

    // MARK: Crop

    @Published var aspect = CropAspect.free
    /// Fixed aspects run portrait (taller than wide) when true.
    @Published var cropPortrait = false

    /// Picks an aspect and fits the largest crop of it, centred, in the picture.
    func setAspect(_ a: CropAspect) {
        aspect = a
        guard let size = source?.size, let ratio = cropRatio(a, imageSize: size) else { return }
        // Normalized width / height that gives `ratio` in pixels.
        let n = ratio * Double(size.height / size.width)
        let (w, h) = n >= 1 ? (1.0, 1 / n) : (n, 1.0)
        settings.crop = EditSettings.Crop(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    /// The aspect a saved crop was made at (within rounding), setting `portrait` to match;
    /// free if none fits.
    private static func aspect(of crop: EditSettings.Crop, imageSize: CGSize, portrait: inout Bool) -> CropAspect {
        guard !crop.isFull, imageSize.width > 0, imageSize.height > 0, crop.width > 0, crop.height > 0 else { return .free }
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

    // MARK: Masks

    /// Measures people (Vision) and the scene (Core ML) once per photo, in the background.
    func findMasks() {
        guard case .unknown = masks, let source else { return }
        masks = .finding
        let base = settings.baseExposure, name = self.name
        Task {
            let t0 = Date()
            let measured = await Background.raw { Result { try EditMasks.measure(source, baseExposure: base) } }
            guard case .success(let result) = measured else {
                if case .failure(let error) = measured {
                    masks = .failed(error.localizedDescription)
                    log("Edit \(name): masks failed: \(error.localizedDescription)")
                }
                return
            }
            masks = .found(result)
            let cover = MaskRegion.allCases
                .map { String(format: "%@ %.0f%%", $0.rawValue, (result.coverage($0) ?? 0) * 100) }
                .joined(separator: ", ")
            log(String(format: "Edit %@: masks in %.2f s: %@%@", name, Date().timeIntervalSince(t0), cover,
                       result.sceneError.map { " (scene masks failed: \($0))" } ?? ""))
            pictureChanged()
        }
    }

    /// Whether any of the target's regions was found in this photo.
    func isAvailable(_ target: MaskTarget) -> Bool {
        if target == .faces { return !(masks.masks?.faces?.faces.isEmpty ?? true) }
        return target.regions.contains { masks.masks?.has($0) ?? false }
    }

    // MARK: Zoom

    private static let wholePicture = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// The part of the picture on screen (normalized); the scopes measure only this.
    private var visible = EditorModel.wholePicture
    private var detailTask: Task<Void, Never>?
    private var detailGeneration = 0
    /// The detail render wanted now, readable from the render queue.
    private let latestDetail = LatestGeneration()

    func setVisibleRect(_ rect: CGRect) {
        guard rect != visible else { return }
        visible = rect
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
        scheduleDetail()
        scheduleThumbnails()
    }

    /// Once zoom, pan and sliders have been still for a moment, renders the visible area from
    /// the full-resolution RAW (Core Image decodes only that region).
    private func scheduleDetail() {
        detailTask?.cancel()
        let zoomed = visible.width < 0.85 || visible.height < 0.85
        guard zoomed, tool != .crop, !showingOriginal, overlay == nil, let source else { return }
        detailGeneration += 1
        latestDetail.set(detailGeneration)
        let generation = detailGeneration
        let region = visible, s = settings
        detailTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, !self.dragging, generation == self.detailGeneration else { return }
            let analysis = self.analysis, masks = self.masks.masks, zoom = self.scopeZoom
            let latest = self.latestDetail
            latest.set(generation)
            // One full-resolution decode at a time (they're large), skipping any that went stale
            // while waiting their turn.
            let rendered = await Background.raw { () -> (image: CGImage, rect: CGRect, traces: (CGImage?, CGImage?)?)? in
                guard latest.get() == generation else { return nil }
                return Self.renderDetail(source, settings: s, region: region, analysis: analysis, masks: masks,
                                         scopeZoom: zoom)
            }
            guard !Task.isCancelled, generation == self.detailGeneration, let rendered else { return }
            self.detail = (UIImage(cgImage: rendered.image), rendered.rect)
            // Scopes from the full-resolution pixels on screen, while the view stays put.
            if region == self.visible, zoom == self.scopeZoom, let traces = rendered.traces {
                (self.vectorTrace, self.waveformTrace) = traces
            }
        }
    }

    /// The `region` (normalized in the finished picture) at about 1600 px on its long side, or
    /// full resolution if that's less. Returns the rect actually rendered (pixel-rounded).
    nonisolated private static func renderDetail(_ source: EditRenderer.Source, settings s: EditSettings,
                                                 region: CGRect, analysis: EditAnalysis?, masks: EditMasks?,
                                                 scopeZoom: Double)
        -> (image: CGImage, rect: CGRect, traces: (CGImage?, CGImage?)?)? {
        let c = s.crop.clamped
        let full = CGSize(width: source.size.width * c.width, height: source.size.height * c.height)
        let regionLong = max(region.width * full.width, region.height * full.height)
        let scale = min(1, 1600 / max(regionLong, 1))
        guard let finished = try? EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
        else { return nil }
        let e = finished.extent
        let px = region.denormalized(in: e).integral.intersection(e)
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
            // Before: a film edit shows Standard with no edits, in its current crop.
            var s = showingOriginal ? (settings.usesFilm ? settings.before : opened.cleared) : settings
            if tool == .crop { s.crop = .full }
            let allowDecode = !dragging
            let zoom = scopeZoom
            let cache = self.cache
            let region = tool == .crop ? Self.wholePicture : visible
            let masks = self.masks.masks, overlay = self.overlay
            let result = await Background.decode {
                cache.render(source, settings: s, allowDecode: allowDecode, scopeZoom: zoom,
                             scopeRegion: region, masks: masks, overlay: overlay)
            }
            if let result {
                analysis = result.analysis
                // Same picture (only the scopes moved, e.g. panning): keep the image view as is.
                if preview?.cgImage !== result.image { preview = UIImage(cgImage: result.image) }
                (vectorTrace, waveformTrace) = (result.vectorTrace, result.waveformTrace)
            }
        }
        rendering = false
    }

    // MARK: Noise

    /// Starting noise reduction for this photo (nil: no controls, e.g. a DNG).
    var tunedNoise: EditSettings.Noise? { source?.tunedNoise }

    // MARK: Saving

    /// Renders the full-size photo and saves it as a Photos edit. Returns true when saved.
    func save() async -> Bool {
        guard let session, let source else { return false }
        phase = .saving
        let s = settings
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
            let rendered = await Background.raw { () -> Result<Int, Error> in
                Result {
                    if edit.heic {
                        try EditRenderer.writeHEIC(source, settings: s, to: edit.url)
                    } else {
                        try EditRenderer.writeJPEG(source, settings: s, to: edit.url)
                    }
                    return (try? edit.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                }
            }
            let bytes = try rendered.get()
            log(String(format: "Edit %@: rendered %.1f MB", name, Double(bytes) / 1e6))
            stage("Saving to Photos")
            try await PhotoEditor.commit(session, edit)
            stage("Done")
            log(String(format: "Edit %@: saved in %.1f s", name, Date().timeIntervalSince(started)))
            return true
        } catch {
            log("Edit \(name): save failed at \(saveStage?.text ?? "?"): \(error.localizedDescription)")
            phase = .ready
            message = "Couldn't save: \(error.localizedDescription)"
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
            message = "Couldn't revert: \(error.localizedDescription)"
            return false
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

    private var decoded: CIImage?
    private var decodedWith: EditSettings?
    /// Measured from `decoded` when first needed.
    private var analysis: EditAnalysis?
    /// The last picture, reused when only the scope region or zoom changed (panning, zooming).
    /// What a picture depends on besides the decode.
    private struct Key: Equatable {
        let settings: EditSettings
        let overlay: MaskTarget?
        let hasMasks: Bool
    }
    private var last: (key: Key, image: CGImage, measured: CIImage)?
    private let lock = NSLock()

    func render(_ source: EditRenderer.Source, settings s: EditSettings, allowDecode: Bool, scopeZoom: Double,
                scopeRegion r: CGRect, masks: EditMasks?, overlay: MaskTarget?) -> Result? {
        lock.lock()
        defer { lock.unlock() }
        let needsDecode = decodedWith.map { !$0.sameDecode(as: s) } ?? true
        if needsDecode, allowDecode || decoded == nil {
            guard let image = try? EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge)),
                  // Rendered into memory once, so later passes don't re-decode the RAW.
                  let cg = EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBAh,
                                                              colorSpace: EditRenderer.linearSRGB)
            else { return nil }
            decoded = CIImage(cgImage: cg)
            decodedWith = s
            analysis = nil
            last = nil
        }
        guard let decoded, let decodedWith else { return nil }

        let picture: (image: CGImage, measured: CIImage)
        let key = Key(settings: s, overlay: overlay, hasMasks: masks != nil)
        if let last, last.key == key {
            picture = (last.image, last.measured)
        } else {
            if analysis == nil, EditAnalysis.isNeeded(for: s) {
                analysis = EditAnalysis.analyze(decoded: decoded, settings: decodedWith)
            }
            let base = decodedWith.sameDecode(as: s)
                ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
            let (finished, guide) = EditRenderer.finishWithGuide(base, settings: s, analysis: analysis, masks: masks,
                                                                 keepGuide: overlay != nil)
            var shown = finished
            if let overlay, let masks, let tint = overlay.tint(masks, guide: guide) {
                // Straightened and cropped like the picture so it lines up.
                shown = EditRenderer.geometry(tint, settings: s).composited(over: finished)
            }
            guard let image = EditRenderer.cgImage(shown) else { return nil }
            // Scopes read the rendered picture, not a second pass through the chain, unless it
            // carries the mask tint.
            picture = (image, overlay != nil ? finished : CIImage(cgImage: image))
            last = (key, picture.image, picture.measured)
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

/// What the Masks tool adjusts: People (person and skin) or one scene region.
enum MaskTarget: String, CaseIterable, Identifiable {
    case people = "People", sky = "Sky", greenery = "Greenery", water = "Water"
    /// Face parts (eyes, lips, teeth, hair…): Face Enhance's Skin, Eyes, and Teeth & Lips.
    case faces = "Faces"
    var id: String { rawValue }

    var regions: [MaskRegion] {
        switch self {
        case .people: return [.person, .skin]
        case .sky: return [.sky]
        case .greenery: return [.greenery]
        case .water: return [.water]
        case .faces: return []
        }
    }

    var systemImage: String {
        switch self {
        case .people: return "person.2"
        case .sky: return "cloud.sun"
        case .greenery: return "leaf"
        case .water: return "drop"
        case .faces: return "face.smiling"
        }
    }

    /// Show Mask: each region's mask tinted, straight over the picture before geometry.
    func tint(_ masks: EditMasks, guide: CIImage) -> CIImage? {
        if self == .faces { return masks.faces?.overlay(over: guide.extent) }
        return regions.compactMap { region -> CIImage? in
            guard let mask = EditRenderer.maskImage(region, masks: masks, guide: guide) else { return nil }
            let c = region.tint
            return EditRenderer.maskOverlay(mask, red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
        .reduce(CIImage?.none) { below, tint in below.map { tint.composited(over: $0) } ?? tint }
    }
}

extension MaskRegion {
    /// Show Mask colour: people white, skin warm, sky blue, greenery green, water cyan.
    var tint: (red: Double, green: Double, blue: Double, alpha: Double) {
        switch self {
        case .person: return (1, 1, 1, 0.45)
        case .skin: return (1, 0.45, 0.1, 0.55)
        case .sky: return (0.3, 0.6, 1, 0.6)
        case .greenery: return (0.3, 1, 0.3, 0.6)
        case .water: return (0.1, 0.9, 0.9, 0.6)
        }
    }
}
