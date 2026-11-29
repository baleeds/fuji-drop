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
/// Noise: a RAF starts with noise reduction tuned for its ISO (`NoiseTuning`). With a burst
/// from the camera, Stack averages its frames (`StackPipeline`) into a DNG that then stands in
/// for the RAF as the picture's source (`EditSettings.stack`); the Photos original stays the RAF.
@MainActor
final class EditorModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case ready
        case saving
        case failed(String)
    }

    enum Tool: String, CaseIterable, Identifiable {
        case light = "Light", color = "Color", masks = "Masks", noise = "Noise", crop = "Crop"
        var id: String { rawValue }
    }

    @Published private(set) var phase = Phase.loading
    @Published var settings = EditSettings() {
        didSet {
            guard settings != oldValue else { return }
            // A stack renders from its DNG, a single frame from the photo's RAW.
            if let wanted = source(for: settings), wanted.url != source?.url { sourceChanged(to: wanted) }
            pictureChanged()
        }
    }
    @Published var tool = Tool.light {
        didSet {
            guard tool != oldValue else { return }
            if tool == .masks { findMasks() }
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

    /// Frames from the camera that can be averaged with this photo, in time order.
    struct BurstSource {
        let stack: EditSettings.Stack
        /// The edited photo's camera JPEG (brightness of the stack's DNG).
        let preview: URL?
        /// The frame's RAF, downloaded or cached; nil if it can't be had (camera gone).
        let rawURL: @MainActor (String) async -> URL?
    }

    enum StackState: Equatable {
        case idle
        case running(String)
        case failed(String)
    }

    @Published private(set) var stackState = StackState.idle
    private var stackTask: Task<Void, Never>?
    /// "5 frames, noise ÷ 2.1" for the stack in use.
    var stackSummary: String? { settings.stack.flatMap { stacks[$0.cacheKey]?.summary } }

    let assetID: String
    let name: String
    let burst: BurstSource?
    /// What the picture renders from: the photo's RAW, or a stack's DNG (`settings.stack`).
    private(set) var source: EditRenderer.Source?
    /// The photo's own RAW, copied out of Photos.
    private(set) var rawSource: EditRenderer.Source?
    /// A stack's DNG opened in this session, with its summary and brightness match.
    private struct OpenStack {
        let source: EditRenderer.Source
        let summary: String?
        var baseExposure: Double?
    }
    /// By `EditSettings.Stack.cacheKey`.
    private var stacks: [String: OpenStack] = [:]
    /// The camera's (or Photos') JPEG, small: brightness is matched to it when the source
    /// changes. Loaded when first needed.
    private var referenceImage: CGImage?
    /// The RAW's brightness match, for Before.
    private var rawBaseExposure: Double = 0
    /// Noise sliders as they were before stacking, restored by Use Single Frame.
    private var rawNoise: EditSettings.Noise?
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

    init(assetID: String, name: String, reference: URL?, burst: BurstSource? = nil, log: @escaping (String) -> Void) {
        self.assetID = assetID
        self.name = name
        self.burst = burst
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
            let stack = session.settings?.stack
            let cache = Self.stackCache
            let ready = await Background.raw { () -> Result<Loaded, Error> in
                Result {
                    let source = try EditRenderer.Source(url: raw)
                    // The RAW's brightness match: stored with a single-frame edit, else measured.
                    var cg: CGImage?
                    let base = session.settings.flatMap { $0.stack == nil ? $0.baseExposure : nil } ?? {
                        cg = Self.referenceJPEG(referenceURL, asset: session.asset)
                        return cg.map { EditRenderer.baseExposure(source, matching: $0) }
                    }()
                    let stacked = stack.flatMap { s in cache.entry(key: s.cacheKey, name: s.fileName).flatMap(Self.openStack) }
                    return Loaded(source: source, reference: cg, base: base, stack: stacked)
                }
            }
            let loaded = try ready.get()
            rawSource = loaded.source
            source = loaded.source
            referenceImage = loaded.reference
            rawBaseExposure = loaded.base ?? 0
            // A stacked edit shows (and was cropped on) its stack's DNG.
            let shown = loaded.stack?.source ?? loaded.source
            cropPortrait = shown.size.height > shown.size.width
            var start = session.settings ?? EditSettings()
            if session.settings == nil {
                start.baseExposure = rawBaseExposure
                start.noise = loaded.source.tunedNoise
            }
            if let stack, let stacked = loaded.stack {
                stacks[stack.cacheKey] = OpenStack(source: stacked.source, summary: stacked.summary,
                                                   baseExposure: session.settings?.baseExposure)
            }
            opened = start
            wasEdited = session.settings != nil || session.hasOtherEdit || session.hasNewerEdit
            var notes: [String] = []
            if session.hasOtherEdit { notes.append("Edited in Photos: saving replaces that edit.") }
            if session.hasNewerEdit { notes.append("Edited in a newer Keepers: saving here replaces that edit.") }
            aspect = Self.aspect(of: start.crop, imageSize: shown.size, portrait: &cropPortrait)
            if let stack, loaded.stack == nil {
                // The stack's DNG was cleared from this phone: carry on from the single frame.
                rawNoise = loaded.source.tunedNoise
                let hadWhiteBalance = start.temperature != nil || start.tint != nil
                var single = converted(start, from: nil, to: loaded.source, baseExposure: rawBaseExposure)
                single.stack = nil
                start = single
                opened = single // Undo Changes comes back here, not to a stack that can't render
                notes.append("The stack of \(stack.names.count) frames is no longer on this phone: "
                    + (burst == nil ? "showing the single photo" : "stack again under Noise")
                    + (hadWhiteBalance ? ", white balance back to as shot." : "."))
            }
            if !notes.isEmpty { message = notes.joined(separator: " ") }
            phase = .ready
            settings = start
            if start.usesMasks { findMasks() }
            requestRender()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private struct Loaded: @unchecked Sendable {
        let source: EditRenderer.Source
        let reference: CGImage?
        let base: Double?
        let stack: (source: EditRenderer.Source, summary: String?)?
    }

    /// The camera's JPEG (cached preview), else the one saved in Photos. Blocking.
    nonisolated private static func referenceJPEG(_ url: URL?, asset: PHAsset) -> CGImage? {
        url.flatMap { ImageLoading.thumbnail(at: $0, maxPixelSize: 256) } ?? photosJPEG(asset)
    }

    /// `referenceImage`, loading it the first time.
    private func loadReference() async -> CGImage? {
        if let referenceImage { return referenceImage }
        guard let asset = session?.asset else { return nil }
        let url = reference
        referenceImage = await Background.decode { Self.referenceJPEG(url, asset: asset) }
        return referenceImage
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

    /// Every slider back to its start for the current source (brightness match, tuned noise
    /// reduction); a stack stays stacked.
    func reset() {
        var s = settings.cleared
        s.stack = settings.stack
        s.noise = tunedNoise
        settings = s
    }

    /// The photo before this edit: its RAW at Apple's defaults, matched in brightness.
    private var original: EditSettings {
        var s = EditSettings()
        s.baseExposure = rawBaseExposure
        return s
    }

    private func source(for s: EditSettings) -> EditRenderer.Source? {
        if let stack = s.stack, let stacked = stacks[stack.cacheKey] { return stacked.source }
        return rawSource
    }

    /// A stack's DNG and the RAF differ in size (LibRaw keeps a few more border pixels; a stack
    /// is cropped to what every frame covers), so the masks are measured again.
    private func sourceChanged(to new: EditRenderer.Source) {
        source = new
        aspect = Self.aspect(of: settings.crop, imageSize: new.size, portrait: &cropPortrait)
        if case .unknown = masks { return }
        masks = .unknown
        if tool == .masks || settings.usesMasks { findMasks() }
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
            // Measured for a source since swapped (stacked or back to one frame): that one's
            // measurement is under way.
            guard self.source?.url == source.url else { return }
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
        target.regions.contains { masks.masks?.has($0) ?? false }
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
        while pending, self.source != nil {
            pending = false
            var s = showingOriginal ? original : settings
            guard let source = showingOriginal ? (self.rawSource ?? self.source) : self.source else { break }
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

    // MARK: Noise and stacking

    /// Stack DNGs, kept across sessions like HDR merges (a stack takes tens of seconds).
    nonisolated static let stackCache = MergeCache(directory: FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Stacks", isDirectory: true))

    /// Starting noise reduction for the source in use (nil: no controls, e.g. a stack's DNG).
    var tunedNoise: EditSettings.Noise? { source?.tunedNoise }

    var isStacking: Bool { if case .running = stackState { return true } else { return false } }

    /// Downloads the burst's RAFs, stacks them (or reuses a stack made earlier) and switches
    /// the picture to the stack.
    func stackBurst() {
        guard let burst, !isStacking, rawSource != nil else { return }
        stackState = .running("Looking for an earlier stack")
        stackTask = Task { await runStack(burst.stack, burst: burst) }
    }

    /// Stops a stack in progress (Cancel, or the editor closing). A stack already being
    /// computed finishes into the cache, so stacking again later reuses it.
    func cancelStack() {
        guard isStacking else { return }
        stackTask?.cancel()
        stackTask = nil
        stackState = .idle
    }

    /// Back to the photo's own RAW, with the noise sliders as they were.
    func useSingleFrame() {
        guard settings.stack != nil, !isStacking, let raw = rawSource else { return }
        var s = converted(settings, from: source, to: raw, baseExposure: rawBaseExposure)
        s.stack = nil
        settings = s
    }

    private func runStack(_ stack: EditSettings.Stack, burst: BurstSource) async {
        let key = stack.cacheKey, name = stack.fileName, cache = Self.stackCache
        let started = Date()
        func fail(_ reason: String) {
            guard !Task.isCancelled else { return } // cancelStack already reset the state
            stackState = .failed(reason)
            log("Stack \(name) failed: \(reason)")
        }
        if stacks[key] != nil { return await use(stack) }
        var found = await Background.decode { cache.entry(key: key, name: name) }
        if found == nil {
            // Hard links in our own folder: the RAF cache keeps only a few files.
            let work = folder.appendingPathComponent("Stack-\(key)", isDirectory: true)
            try? FileManager.default.removeItem(at: work)
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            var raws: [URL] = []
            for (i, frame) in stack.names.enumerated() {
                guard !Task.isCancelled else { return }
                stackState = .running("Downloading \(i + 1) of \(stack.names.count)")
                guard let url = await burst.rawURL(frame) else { return fail("Couldn't download \(frame)") }
                let link = work.appendingPathComponent(url.lastPathComponent)
                guard (try? FileManager.default.linkOrCopy(url, to: link)) != nil else { return fail("Couldn't copy \(frame)") }
                raws.append(link)
            }
            guard !Task.isCancelled else { return }
            stackState = .running("Stacking \(raws.count) frames")
            let out = cache.folder(key: key), sources = raws, preview = burst.preview, reference = stack.reference
            let progress: @Sendable (String) -> Void = { [weak self] step in
                Task { @MainActor in
                    if case .running = self?.stackState { self?.stackState = .running(step) }
                }
            }
            // The raw queue runs one job at a time, so another editor stacking the same burst
            // either finished first (reuse its stack) or waits: no two writes to one folder.
            let result = await Background.raw { () -> Result<(MergeCache.Entry, [String]), Error> in
                if let made = cache.entry(key: key, name: name) { return .success((made, ["reused a stack made meanwhile"])) }
                do {
                    let o = try StackPipeline.run(raws: sources, reference: reference, preview: preview, name: name,
                                                  into: out, progress: progress)
                    Self.writeSummary(Self.summary(o), for: o.dng)
                    return .success((MergeCache.Entry(dng: o.dng, jpeg: o.jpeg), o.report))
                } catch {
                    try? FileManager.default.removeItem(at: out)
                    return .failure(error)
                }
            }
            switch result {
            case .failure(let error):
                return fail(error.localizedDescription)
            case .success(let (entry, report)):
                report.forEach { log("Stack \(name): \($0)") }
                log(String(format: "Stack %@: done in %.1f s", name, Date().timeIntervalSince(started)))
                found = entry
                Task { await Background.decode { cache.prune() } }
            }
        }
        guard !Task.isCancelled else { return }
        guard let entry = found else { return fail("The stack wasn't written") }
        guard let opened = await Background.raw({ Self.openStack(entry) }) else { return fail("Couldn't open the stacked DNG") }
        stacks[key] = OpenStack(source: opened.source, summary: opened.summary)
        await use(stack)
    }

    /// Switches the picture to a stack already opened. The slow part (matching its brightness)
    /// comes first; the settings are converted afterwards, so edits made meanwhile are kept.
    private func use(_ stack: EditSettings.Stack) async {
        guard let stacked = stacks[stack.cacheKey] else { return }
        stackState = .running("Switching to the stack")
        let base = await stackBaseExposure(stack.cacheKey)
        guard !Task.isCancelled else { return }
        if settings.stack == nil { rawNoise = settings.noise }
        var s = converted(settings, from: source, to: stacked.source, baseExposure: base)
        s.stack = stack
        stackState = .idle
        settings = s
    }

    /// A stack's brightness match to the camera's JPEG, measured once.
    private func stackBaseExposure(_ key: String) async -> Double? {
        guard let stacked = stacks[key] else { return nil }
        if let base = stacked.baseExposure { return base }
        guard let reference = await loadReference() else { return nil }
        let source = stacked.source
        let base = await Background.raw { EditRenderer.baseExposure(source, matching: reference) }
        stacks[key]?.baseExposure = base
        return base
    }

    /// A cached stack's DNG and summary line. Blocking.
    nonisolated private static func openStack(_ e: MergeCache.Entry) -> (source: EditRenderer.Source, summary: String?)? {
        (try? EditRenderer.Source(url: e.dng)).map { ($0, readSummary(e.dng)) }
    }

    /// `s` carried over to another source (RAF ↔ stack DNG): brightness matched to the camera's
    /// JPEG (`baseExposure`, nil: unchanged), white balance kept as an offset from each file's
    /// as-shot (they read differently), the crop kept on the same pixels, noise sliders only
    /// where Core Image has them. Without `old` (a stack that can't be opened any more) the
    /// white balance can't be carried over and goes back to as shot.
    private func converted(_ s: EditSettings, from old: EditRenderer.Source?, to new: EditRenderer.Source,
                           baseExposure: Double?) -> EditSettings {
        var out = s
        if let baseExposure { out.baseExposure = baseExposure }
        if let old {
            if let t = s.temperature { out.temperature = new.kelvin(miredOffset: old.miredOffset(of: t)) }
            if let tint = s.tint { out.tint = new.asShotTint + (tint - old.asShotTint) }
            out.crop = s.crop.moved(from: old.size, to: new.size)
        } else {
            out.temperature = nil
            out.tint = nil
        }
        out.noise = new.hasNoiseControls ? (rawNoise ?? new.tunedNoise) : nil
        return out
    }

    nonisolated private static func summary(_ o: StackPipeline.Output) -> String {
        String(format: "%d frames, noise ÷ %.1f", o.framesUsed, Double(o.averageFrames).squareRoot())
    }

    /// The summary line lives next to the stack's DNG, so a reused stack can show it too.
    nonisolated private static func summaryURL(_ dng: URL) -> URL {
        dng.deletingPathExtension().appendingPathExtension("txt")
    }

    nonisolated private static func writeSummary(_ text: String, for dng: URL) {
        try? text.write(to: summaryURL(dng), atomically: true, encoding: .utf8)
    }

    nonisolated private static func readSummary(_ dng: URL) -> String? {
        try? String(contentsOf: summaryURL(dng), encoding: .utf8)
    }

    // MARK: Saving

    /// Renders the full-size photo and saves it as a Photos edit. Returns true when saved.
    func save() async -> Bool {
        guard let session, let source, !isStacking else { return false }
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
            let finished = EditRenderer.finish(base, settings: s, analysis: analysis, masks: masks)
            var shown = finished
            if let overlay, let masks, let tint = overlay.tint(masks, guide: base) {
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
    var id: String { rawValue }

    var regions: [MaskRegion] {
        switch self {
        case .people: return [.person, .skin]
        case .sky: return [.sky]
        case .greenery: return [.greenery]
        case .water: return [.water]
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

    /// Show Mask: each region's mask tinted, straight over the picture before geometry.
    func tint(_ masks: EditMasks, guide: CIImage) -> CIImage? {
        regions.compactMap { region -> CIImage? in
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
