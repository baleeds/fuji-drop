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
        case light = "Light", color = "Color", noise = "Noise", crop = "Crop"
        var id: String { rawValue }
    }

    @Published private(set) var phase = Phase.loading
    @Published var settings = EditSettings() {
        didSet {
            guard settings != oldValue else { return }
            // A stack renders from its DNG, a single frame from the photo's RAW.
            if let wanted = source(for: settings), wanted.url != source?.url { source = wanted }
            stackSummary = settings.stack.flatMap { stackSummaries[$0.cacheKey] }
            pictureChanged()
        }
    }
    @Published var tool = Tool.light { didSet { if tool != oldValue { pictureChanged() } } }
    /// Shows the photo before this edit (press and hold the picture).
    @Published var showingOriginal = false { didSet { if showingOriginal != oldValue { pictureChanged() } } }
    /// A full-resolution rendering of the zoomed-in area, drawn over the preview.
    @Published private(set) var detail: (image: UIImage, rect: CGRect)?
    @Published private(set) var preview: UIImage?
    @Published private(set) var vectorTrace: CGImage?
    @Published private(set) var waveformTrace: CGImage?
    @Published var scopeZoom: Double = 1 { didSet { if scopeZoom != oldValue { requestRender() } } }
    /// White-balance dropper armed: the next tap on the picture sets white balance.
    @Published var pickingNeutral = false
    @Published private(set) var message: String?
    /// What saving is doing now, and since when, for the saving overlay.
    @Published private(set) var saveStage: (text: String, since: Date)?

    /// Frames from the camera that can be averaged with this photo, in time order.
    struct BurstSource {
        let names: [String]
        /// Camera keys (camera/name-size), same order.
        let keys: [String]
        /// The edited photo's index.
        let reference: Int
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
    /// "5 frames, noise ÷ 2.1" for the stack in use.
    @Published private(set) var stackSummary: String?

    let assetID: String
    let name: String
    let burst: BurstSource?
    /// What the picture renders from: the photo's RAW, or a stack's DNG (`settings.stack`).
    private(set) var source: EditRenderer.Source?
    /// The photo's own RAW, copied out of Photos.
    private(set) var rawSource: EditRenderer.Source?
    /// Stack DNGs opened in this session, by `EditSettings.Stack.cacheKey`.
    private var stackSources: [String: EditRenderer.Source] = [:]
    private var stackSummaries: [String: String] = [:]
    /// The camera's (or Photos') JPEG, small: brightness is matched to it when the source changes.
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
                    let cg = referenceURL.flatMap { ImageLoading.thumbnail(at: $0, maxPixelSize: 256) }
                        ?? Self.photosJPEG(session.asset)
                    // The RAW's brightness match: stored with a single-frame edit, else measured.
                    let base = session.settings.flatMap { $0.stack == nil ? $0.baseExposure : nil }
                        ?? cg.map { EditRenderer.baseExposure(source, matching: $0) }
                    let stacked = stack.flatMap { s in
                        cache.entry(key: s.cacheKey, name: s.fileName).flatMap { e in
                            (try? EditRenderer.Source(url: e.dng)).map { ($0, Self.readSummary(e.dng)) }
                        }
                    }
                    return Loaded(source: source, reference: cg, base: base, stack: stacked?.0, summary: stacked?.1)
                }
            }
            let loaded = try ready.get()
            rawSource = loaded.source
            source = loaded.source
            referenceImage = loaded.reference
            rawBaseExposure = loaded.base ?? 0
            cropPortrait = loaded.source.size.height > loaded.source.size.width
            var start = session.settings ?? EditSettings()
            if session.settings == nil {
                start.baseExposure = rawBaseExposure
                if loaded.source.hasNoiseControls { start.noise = NoiseTuning.start(iso: loaded.source.iso) }
            }
            if let stack, let stacked = loaded.stack {
                stackSources[stack.cacheKey] = stacked
                stackSummaries[stack.cacheKey] = loaded.summary
                source = stacked
                stackSummary = loaded.summary
            }
            opened = start
            wasEdited = session.settings != nil || session.hasOtherEdit
            if session.hasOtherEdit { message = "Edited in Photos: saving replaces that edit." }
            if let stack, loaded.stack == nil {
                // The stack's DNG was cleared from this phone: carry on from the single frame.
                rawNoise = loaded.source.hasNoiseControls ? NoiseTuning.start(iso: loaded.source.iso) : nil
                var single = await converted(start, from: nil, to: loaded.source)
                single.stack = nil
                start = single
                opened = single // Undo Changes comes back here, not to a stack that can't render
                message = "The stack of \(stack.names.count) frames is no longer on this phone: "
                    + (burst == nil ? "showing the single photo." : "stack again under Noise.")
            }
            phase = .ready
            settings = start
            requestRender()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private struct Loaded: @unchecked Sendable {
        let source: EditRenderer.Source
        let reference: CGImage?
        let base: Double?
        let stack: EditRenderer.Source?
        let summary: String?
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
        var s = EditSettings()
        s.baseExposure = settings.baseExposure
        s.stack = settings.stack
        if let source, source.hasNoiseControls { s.noise = NoiseTuning.start(iso: source.iso) }
        settings = s
    }

    /// The photo before this edit: its RAW at Apple's defaults, matched in brightness.
    private var original: EditSettings {
        var s = EditSettings()
        s.baseExposure = rawBaseExposure
        return s
    }

    private func source(for s: EditSettings) -> EditRenderer.Source? {
        if let stack = s.stack, let stacked = stackSources[stack.cacheKey] { return stacked }
        return rawSource
    }

    func undoChanges() { settings = opened }

    /// A tap on the picture with the dropper armed. `point` is normalized in the shown image.
    func pickNeutral(at point: CGPoint) {
        pickingNeutral = false
        guard let source else { return }
        // The shown image is straightened (and cropped unless the crop tool is open); map back
        // to the decoded image.
        let decodedPoint = Self.decodedPoint(point, settings: settings, cropShown: tool != .crop, size: source.size)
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

    /// Inverse of straighten + crop for one point (normalized, top-left origin).
    static func decodedPoint(_ p: CGPoint, settings s: EditSettings, cropShown: Bool, size: CGSize) -> CGPoint {
        var x = Double(p.x), y = Double(p.y)
        if cropShown {
            let c = s.crop.clamped
            x = c.x + x * c.width
            y = c.y + y * c.height
        }
        guard abs(s.straighten) > 0.001 else { return CGPoint(x: x, y: y) }
        // CIStraightenFilter rotates about the centre and scales up to fill the frame.
        let w = Double(size.width), h = Double(size.height)
        let a = s.straighten * .pi / 180
        let fill = abs(cos(a)) + abs(sin(a)) * max(w / h, h / w)
        let px = (x - 0.5) * w / fill, py = (0.5 - y) * h / fill
        let rx = px * cos(-a) - py * sin(-a), ry = px * sin(-a) + py * cos(-a)
        return CGPoint(x: min(max(rx / w + 0.5, 0), 1), y: min(max(0.5 - ry / h, 0), 1))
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

    // MARK: Zoom

    private static let wholePicture = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// The part of the picture on screen (normalized); the scopes measure only this.
    private var visible = EditorModel.wholePicture
    private var detailTask: Task<Void, Never>?
    private var detailGeneration = 0

    func setVisibleRect(_ rect: CGRect) {
        guard rect != visible else { return }
        visible = rect
        requestRender()
        scheduleDetail()
    }

    /// The picture's content changed: the sharp zoomed area is stale.
    private func pictureChanged() {
        detailGeneration += 1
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
        guard zoomed, tool != .crop, !showingOriginal, let source else { return }
        detailGeneration += 1
        let generation = detailGeneration
        let region = visible, s = settings
        detailTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, !self.dragging, generation == self.detailGeneration else { return }
            let rendered = await Background.decode { Self.renderDetail(source, settings: s, region: region) }
            guard !Task.isCancelled, generation == self.detailGeneration, let rendered else { return }
            self.detail = (UIImage(cgImage: rendered.image), rendered.rect)
        }
    }

    /// The `region` (normalized in the finished picture) at about 1600 px on its long side, or
    /// full resolution if that's less. Returns the rect actually rendered (pixel-rounded).
    nonisolated private static func renderDetail(_ source: EditRenderer.Source, settings s: EditSettings,
                                                 region: CGRect) -> (image: CGImage, rect: CGRect)? {
        let c = s.crop.clamped
        let full = CGSize(width: source.size.width * c.width, height: source.size.height * c.height)
        let regionLong = max(region.width * full.width, region.height * full.height)
        let scale = min(1, 1600 / max(regionLong, 1))
        guard let finished = try? EditRenderer.render(source, settings: s, scale: scale) else { return nil }
        let e = finished.extent
        let px = CGRect(x: e.minX + region.minX * e.width, y: e.minY + (1 - region.maxY) * e.height,
                        width: region.width * e.width, height: region.height * e.height).integral.intersection(e)
        guard px.width >= 1, px.height >= 1, let cg = EditRenderer.cgImage(finished.cropped(to: px)) else { return nil }
        let rect = CGRect(x: (px.minX - e.minX) / e.width, y: 1 - (px.maxY - e.minY) / e.height,
                          width: px.width / e.width, height: px.height / e.height)
        return (cg, rect)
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
            if tool == .crop { s.crop = .full }
            guard let source = showingOriginal ? (self.rawSource ?? self.source) : self.source else { break }
            let allowDecode = !dragging
            let zoom = scopeZoom
            let cache = self.cache
            let longEdge = Self.previewLongEdge
            let region = tool == .crop ? Self.wholePicture : visible
            let result = await Background.decode {
                cache.render(source, settings: s, allowDecode: allowDecode, longEdge: longEdge, scopeZoom: zoom,
                             scopeRegion: region)
            }
            if let result {
                preview = UIImage(cgImage: result.image)
                vectorTrace = result.scopes?.vectorImage()
                waveformTrace = result.scopes?.waveformImage()
            }
        }
        rendering = false
    }

    /// Long edge of the preview decode, in pixels: about the screen's.
    static let previewLongEdge: Double = 1500

    // MARK: Noise and stacking

    /// Stack DNGs, kept across sessions like HDR merges (a stack takes tens of seconds).
    nonisolated static let stackCache = MergeCache(directory: FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Stacks", isDirectory: true))

    /// Starting noise reduction for the source in use (nil: no controls, e.g. a stack's DNG).
    var tunedNoise: EditSettings.Noise? {
        guard let source, source.hasNoiseControls else { return nil }
        return NoiseTuning.start(iso: source.iso)
    }

    var isStacking: Bool { if case .running = stackState { return true } else { return false } }

    /// Downloads the burst's RAFs, stacks them (or reuses a stack made earlier) and switches
    /// the picture to the stack.
    func stackBurst() {
        guard let burst, !isStacking, rawSource != nil else { return }
        let stack = EditSettings.Stack(keys: burst.keys, names: burst.names, reference: burst.reference)
        Task { await runStack(stack, burst: burst) }
    }

    /// Back to the photo's own RAW, with the noise sliders as they were.
    func useSingleFrame() {
        guard settings.stack != nil, let raw = rawSource else { return }
        let current = settings, from = source
        Task {
            var s = await converted(current, from: from, to: raw)
            s.stack = nil
            settings = s
            stackSummary = nil
        }
    }

    private func runStack(_ stack: EditSettings.Stack, burst: BurstSource) async {
        let key = stack.cacheKey, name = stack.fileName, cache = Self.stackCache
        let started = Date()
        func fail(_ reason: String) {
            stackState = .failed(reason)
            log("Stack \(name) failed: \(reason)")
        }
        stackState = .running("Looking for an earlier stack")
        var found = await Background.decode { cache.entry(key: key, name: name) }
        if found == nil {
            // Hard links in our own folder: the RAF cache keeps only a few files.
            let work = folder.appendingPathComponent("Stack-\(key)", isDirectory: true)
            try? FileManager.default.removeItem(at: work)
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            var raws: [URL] = []
            for (i, frame) in burst.names.enumerated() {
                stackState = .running("Downloading \(i + 1) of \(burst.names.count)")
                guard let url = await burst.rawURL(frame) else { return fail("Couldn't download \(frame)") }
                let link = work.appendingPathComponent(url.lastPathComponent)
                guard (try? FileManager.default.linkOrCopy(url, to: link)) != nil else { return fail("Couldn't copy \(frame)") }
                raws.append(link)
            }
            stackState = .running("Stacking \(raws.count) frames")
            let out = cache.folder(key: key), sources = raws, preview = burst.preview, reference = burst.reference
            let progress: @Sendable (String) -> Void = { [weak self] step in
                Task { @MainActor in
                    if case .running = self?.stackState { self?.stackState = .running(step) }
                }
            }
            let result = await Background.raw { () -> Result<StackPipeline.Output, Error> in
                Result {
                    let o = try StackPipeline.run(raws: sources, reference: reference, preview: preview, name: name,
                                                  into: out, progress: progress)
                    Self.writeSummary(Self.summary(o), for: o.dng)
                    return o
                }
            }
            switch result {
            case .failure(let error):
                try? FileManager.default.removeItem(at: out)
                return fail(error.localizedDescription)
            case .success(let output):
                output.report.forEach { log("Stack \(name): \($0)") }
                log(String(format: "Stack %@: done in %.1f s", name, Date().timeIntervalSince(started)))
                found = MergeCache.Entry(dng: output.dng, jpeg: output.jpeg)
                Task { await Background.decode { cache.prune() } }
            }
        }
        guard let entry = found else { return fail("The stack wasn't written") }
        let opened = await Background.raw { (try? EditRenderer.Source(url: entry.dng)).map { ($0, Self.readSummary(entry.dng)) } }
        guard let opened else { return fail("Couldn't open the stacked DNG") }
        let (stacked, summary) = opened
        stackSources[key] = stacked
        stackSummaries[key] = summary
        if settings.stack == nil { rawNoise = settings.noise }
        let current = settings, from = source
        var s = await converted(current, from: from, to: stacked)
        s.stack = stack
        stackSummary = summary
        stackState = .idle
        settings = s
    }

    /// `s` carried over to another source (RAF ↔ stack DNG): brightness matched to the camera's
    /// JPEG again, white balance kept as an offset from each file's as-shot (they read
    /// differently), noise sliders only where Core Image has them.
    private func converted(_ s: EditSettings, from old: EditRenderer.Source?, to new: EditRenderer.Source) async -> EditSettings {
        var out = s
        if new.url == rawSource?.url {
            out.baseExposure = rawBaseExposure
        } else if let reference = referenceImage {
            out.baseExposure = await Background.raw { EditRenderer.baseExposure(new, matching: reference) }
        }
        if let old {
            if let t = s.temperature {
                let mired = 1e6 / new.asShotTemperature + (1e6 / t - 1e6 / old.asShotTemperature)
                out.temperature = min(max(1e6 / max(mired, 20), 2000), 50000)
            }
            if let tint = s.tint { out.tint = new.asShotTint + (tint - old.asShotTint) }
        }
        out.noise = new.hasNoiseControls ? (rawNoise ?? NoiseTuning.start(iso: new.iso)) : nil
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

/// The cached screen-size decode, used only on the render queue (one render at a time).
private final class DecodeCache: @unchecked Sendable {
    struct Result {
        let image: CGImage
        let scopes: Scopes?
    }

    private var decoded: CIImage?
    private var decodedWith: EditSettings?
    private var url: URL?
    private let lock = NSLock()

    func render(_ source: EditRenderer.Source, settings s: EditSettings, allowDecode: Bool,
                longEdge: Double, scopeZoom: Double, scopeRegion r: CGRect) -> Result? {
        lock.lock()
        defer { lock.unlock() }
        let needsDecode = decoded == nil || url != source.url || decodedWith.map { !Self.sameDecode($0, s) } ?? true
        if needsDecode, allowDecode || decoded == nil || url != source.url {
            let scale = longEdge / max(source.size.width, source.size.height)
            guard let image = try? EditRenderer.decode(source, settings: s, scale: scale),
                  // Rendered into memory once, so later passes don't re-decode the RAW.
                  let cg = EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBAh,
                                                              colorSpace: EditRenderer.linearSRGB)
            else { return nil }
            decoded = CIImage(cgImage: cg)
            decodedWith = s
            url = source.url
        }
        guard let decoded, let decodedWith else { return nil }
        let base = Self.sameDecode(decodedWith, s)
            ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
        let finished = EditRenderer.finish(base, settings: s)
        guard let image = EditRenderer.cgImage(finished) else { return nil }
        // Scopes of what's on screen only.
        let e = finished.extent
        let visible = CGRect(x: e.minX + r.minX * e.width, y: e.minY + (1 - r.maxY) * e.height,
                             width: r.width * e.width, height: r.height * e.height).integral.intersection(e)
        let measured = visible.width >= 2 && visible.height >= 2 ? finished.cropped(to: visible) : finished
        return Result(image: image, scopes: Scopes.measure(measured, zoom: scopeZoom))
    }

    private static func sameDecode(_ a: EditSettings, _ b: EditSettings) -> Bool {
        a.exposure == b.exposure && a.baseExposure == b.baseExposure && a.temperature == b.temperature && a.tint == b.tint
            && a.noise == b.noise
    }
}
