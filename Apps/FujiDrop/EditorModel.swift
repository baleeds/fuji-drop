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
@MainActor
final class EditorModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case ready
        case saving
        case failed(String)
    }

    enum Tool: String, CaseIterable, Identifiable {
        case light = "Light", color = "Color", masks = "Masks", crop = "Crop"
        var id: String { rawValue }
    }

    @Published private(set) var phase = Phase.loading
    @Published var settings = EditSettings() { didSet { if settings != oldValue { pictureChanged() } } }
    @Published var tool = Tool.light {
        didSet {
            guard tool != oldValue else { return }
            if tool == .masks { findMasks() }
            // A slider torn down mid-drag may never report the drag's end.
            dragging = false
            pictureChanged()
        }
    }

    /// Vision's people and skin masks, found the first time the People tool is used.
    enum PeopleState {
        case unknown, finding, none
        case found(PeopleMask)

        var mask: PeopleMask? { if case .found(let m) = self { return m } else { return nil } }
    }

    @Published private(set) var people = PeopleState.unknown

    /// The scene model's sky, greenery and water masks, found the first time the Masks tool is used.
    enum SceneState {
        case unknown, finding
        case failed(String)
        case found(SceneMask)

        var mask: SceneMask? { if case .found(let m) = self { return m } else { return nil } }
    }

    @Published private(set) var scene = SceneState.unknown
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
    /// Whether the photo had an edit (from Keepers or elsewhere) when it was opened.
    private(set) var wasEdited = false

    func load() async {
        do {
            let session = try await PhotoEditor.open(assetID: assetID, into: folder)
            self.session = session
            let raw = session.raw, referenceURL = reference
            let ready = await Background.raw { () -> Result<(EditRenderer.Source, Double?), Error> in
                Result {
                    let source = try EditRenderer.Source(url: raw)
                    guard session.settings == nil else { return (source, nil) }
                    let cg = referenceURL.flatMap { ImageLoading.thumbnail(at: $0, maxPixelSize: 256) }
                        ?? Self.photosJPEG(session.asset)
                    return (source, cg.map { EditRenderer.baseExposure(source, matching: $0) })
                }
            }
            let (source, base) = try ready.get()
            self.source = source
            cropPortrait = source.size.height > source.size.width
            var start = session.settings ?? EditSettings()
            if let base { start.baseExposure = base }
            opened = start
            wasEdited = session.settings != nil || session.hasOtherEdit || session.hasNewerEdit
            if session.hasOtherEdit { message = "Edited in Photos: saving replaces that edit." }
            if session.hasNewerEdit { message = "Edited in a newer Keepers: saving here replaces that edit." }
            aspect = Self.aspect(of: start.crop, imageSize: source.size, portrait: &cropPortrait)
            phase = .ready
            settings = start
            if start.needsPeopleMask { findPeople() }
            if start.usesScene { findScene() }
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
        }
    }

    func reset() { settings = opened.cleared }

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

    /// Finds the people and scene masks (each once per photo).
    func findMasks() {
        findPeople()
        findScene()
    }

    /// Runs Vision once per photo, in the background (~0.5 s; longer the first time).
    func findPeople() {
        guard case .unknown = people, let source else { return }
        people = .finding
        let base = settings.baseExposure
        Task {
            let mask = await Background.raw { try? PeopleMask.measure(source, baseExposure: base) }
            people = mask.map { .found($0) } ?? .none
            pictureChanged()
        }
    }

    /// Runs the scene model once per photo, in the background.
    func findScene() {
        guard case .unknown = scene, let source else { return }
        scene = .finding
        let base = settings.baseExposure, name = self.name
        Task {
            let t0 = Date()
            let result = await Background.raw { () -> Result<SceneMask?, Error> in
                Result { try SceneMask.measure(source, baseExposure: base) }
            }
            switch result {
            case .success(let mask?):
                scene = .found(mask)
                let cover = SceneGroup.allCases
                    .map { String(format: "%@ %.0f%%", $0.rawValue, (mask.coverage[$0] ?? 0) * 100) }
                    .joined(separator: ", ")
                log(String(format: "Edit %@: scene masks in %.2f s (model %.0f ms): %@",
                           name, Date().timeIntervalSince(t0), mask.inferenceSeconds * 1000, cover))
            case .success(nil):
                scene = .failed("Couldn't read the photo")
            case .failure(let error):
                scene = .failed(error.localizedDescription)
                log("Edit \(name): scene masks failed: \(error.localizedDescription)")
            }
            pictureChanged()
        }
    }

    /// Whether the selected mask target was found in this photo.
    func isAvailable(_ target: MaskTarget) -> Bool {
        if let group = target.group { return scene.mask?.has(group) ?? false }
        return people.mask != nil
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
            let analysis = self.analysis, people = self.people.mask, scene = self.scene.mask, zoom = self.scopeZoom
            let latest = self.latestDetail
            latest.set(generation)
            // One full-resolution decode at a time (they're large), skipping any that went stale
            // while waiting their turn.
            let rendered = await Background.raw { () -> (image: CGImage, rect: CGRect, traces: (CGImage?, CGImage?)?)? in
                guard latest.get() == generation else { return nil }
                return Self.renderDetail(source, settings: s, region: region, analysis: analysis, people: people,
                                         scene: scene, scopeZoom: zoom)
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
                                                 region: CGRect, analysis: EditAnalysis?, people: PeopleMask?,
                                                 scene: SceneMask?, scopeZoom: Double)
        -> (image: CGImage, rect: CGRect, traces: (CGImage?, CGImage?)?)? {
        let c = s.crop.clamped
        let full = CGSize(width: source.size.width * c.width, height: source.size.height * c.height)
        let regionLong = max(region.width * full.width, region.height * full.height)
        let scale = min(1, 1600 / max(regionLong, 1))
        guard let finished = try? EditRenderer.render(source, settings: s, scale: scale, analysis: analysis,
                                                      people: people, scene: scene)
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
            var s = showingOriginal ? opened.cleared : settings
            if tool == .crop { s.crop = .full }
            let allowDecode = !dragging
            let zoom = scopeZoom
            let cache = self.cache
            let region = tool == .crop ? Self.wholePicture : visible
            let peopleMask = people.mask, sceneMask = scene.mask, overlay = self.overlay
            let result = await Background.decode {
                cache.render(source, settings: s, allowDecode: allowDecode, scopeZoom: zoom,
                             scopeRegion: region, people: peopleMask, scene: sceneMask, overlay: overlay)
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
    private var last: (settings: EditSettings, overlay: MaskTarget?, hasPeople: Bool, hasScene: Bool,
                       image: CGImage, measured: CIImage)?
    private let lock = NSLock()

    func render(_ source: EditRenderer.Source, settings s: EditSettings, allowDecode: Bool, scopeZoom: Double,
                scopeRegion r: CGRect, people: PeopleMask?, scene: SceneMask?, overlay: MaskTarget?) -> Result? {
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
        if let last, last.settings == s, last.overlay == overlay, last.hasPeople == (people != nil),
           last.hasScene == (scene != nil) {
            picture = (last.image, last.measured)
        } else {
            if analysis == nil, EditAnalysis.isNeeded(for: s) {
                analysis = EditAnalysis.analyze(decoded: decoded, settings: decodedWith)
            }
            let base = decodedWith.sameDecode(as: s)
                ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
            let finished = EditRenderer.finish(base, settings: s, analysis: analysis, people: people, scene: scene)
            var shown = finished
            if let overlay, let tint = Self.overlay(overlay, people: people, scene: scene, guide: base) {
                // Straightened and cropped like the picture so it lines up.
                shown = EditRenderer.geometry(tint, settings: s).composited(over: finished)
            }
            guard let image = EditRenderer.cgImage(shown) else { return nil }
            // Scopes read the rendered picture, not a second pass through the chain, unless it
            // carries the mask tint.
            picture = (image, overlay != nil ? finished : CIImage(cgImage: image))
            last = (s, overlay, people != nil, scene != nil, picture.image, picture.measured)
        }

        // Scopes of what's on screen only, drawn here rather than on the main actor.
        let e = picture.measured.extent
        let visible = r.denormalized(in: e).integral.intersection(e)
        let region = visible.width >= 2 && visible.height >= 2 ? picture.measured.cropped(to: visible) : picture.measured
        let scopes = Scopes.measure(region, zoom: scopeZoom)
        return Result(image: picture.image, vectorTrace: scopes?.vectorImage(), waveformTrace: scopes?.waveformImage(),
                      analysis: analysis)
    }

    /// The tint for Show Mask: the people and skin, or one scene mask (minus the people).
    private static func overlay(_ target: MaskTarget, people: PeopleMask?, scene: SceneMask?, guide: CIImage) -> CIImage? {
        guard let group = target.group else {
            return people.map { EditRenderer.maskOverlay($0, guide: guide) }
        }
        guard let scene, let mask = EditRenderer.sceneMask(group, scene: scene, people: people, guide: guide) else { return nil }
        let c = target.tint
        return EditRenderer.maskOverlay(mask, red: c.red, green: c.green, blue: c.blue)
    }
}

/// What the Masks tool adjusts: people (Vision) or a scene-model region.
enum MaskTarget: String, CaseIterable, Identifiable {
    case people = "People", sky = "Sky", greenery = "Greenery", water = "Water"
    var id: String { rawValue }

    /// The scene model's group; nil for people.
    var group: SceneGroup? {
        switch self {
        case .people: return nil
        case .sky: return .sky
        case .greenery: return .vegetation
        case .water: return .water
        }
    }

    /// The settings it edits (scene targets only).
    var adjustments: WritableKeyPath<EditSettings, EditSettings.MaskAdjustments>? {
        switch self {
        case .people: return nil
        case .sky: return \.sky
        case .greenery: return \.greenery
        case .water: return \.water
        }
    }

    var systemImage: String {
        switch self {
        case .people: return "person.2"
        case .sky: return "cloud.sun"
        case .greenery: return "leaf"
        case .water: return "drop"
        }
    }

    /// Show Mask colour.
    var tint: (red: Double, green: Double, blue: Double) {
        switch self {
        case .people: return (1, 1, 1)
        case .sky: return (0.3, 0.6, 1)
        case .greenery: return (0.3, 1, 0.3)
        case .water: return (0.1, 0.9, 0.9)
        }
    }
}
