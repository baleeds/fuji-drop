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
        case light = "Light", color = "Color", people = "People", crop = "Crop"
        var id: String { rawValue }
    }

    @Published private(set) var phase = Phase.loading
    @Published var settings = EditSettings() { didSet { if settings != oldValue { pictureChanged() } } }
    @Published var tool = Tool.light {
        didSet {
            guard tool != oldValue else { return }
            if tool == .people { findPeople() }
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
    /// Tints what the People tool will change: people white, skin warm.
    @Published var showMask = false { didSet { if showMask != oldValue { pictureChanged() } } }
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
            wasEdited = session.settings != nil || session.hasOtherEdit
            if session.hasOtherEdit { message = "Edited in Photos: saving replaces that edit." }
            phase = .ready
            settings = start
            if start.usesPeople { findPeople() }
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

    func reset() { settings = opened.withBase(opened.baseExposure, from: EditSettings()) }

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

    // MARK: People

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
        guard zoomed, tool != .crop, !showingOriginal, !showMask, let source else { return }
        detailGeneration += 1
        let generation = detailGeneration
        let region = visible, s = settings
        detailTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, !self.dragging, generation == self.detailGeneration else { return }
            var analysis = self.analysis, zoom = self.scopeZoom
            analysis?.people = self.people.mask
            let rendered = await Background.decode {
                Self.renderDetail(source, settings: s, region: region, analysis: analysis, scopeZoom: zoom)
            }
            guard !Task.isCancelled, generation == self.detailGeneration, let rendered else { return }
            self.detail = (UIImage(cgImage: rendered.image), rendered.rect)
            // Scopes from the full-resolution pixels on screen, while the view stays put.
            if region == self.visible, zoom == self.scopeZoom, let scopes = rendered.scopes {
                self.vectorTrace = scopes.vectorImage()
                self.waveformTrace = scopes.waveformImage()
            }
        }
    }

    /// The `region` (normalized in the finished picture) at about 1600 px on its long side, or
    /// full resolution if that's less. Returns the rect actually rendered (pixel-rounded).
    nonisolated private static func renderDetail(_ source: EditRenderer.Source, settings s: EditSettings,
                                                 region: CGRect, analysis: EditAnalysis?,
                                                 scopeZoom: Double) -> (image: CGImage, rect: CGRect, scopes: Scopes?)? {
        let c = s.crop.clamped
        let full = CGSize(width: source.size.width * c.width, height: source.size.height * c.height)
        let regionLong = max(region.width * full.width, region.height * full.height)
        let scale = min(1, 1600 / max(regionLong, 1))
        guard let finished = try? EditRenderer.render(source, settings: s, scale: scale, analysis: analysis) else { return nil }
        let e = finished.extent
        let px = CGRect(x: e.minX + region.minX * e.width, y: e.minY + (1 - region.maxY) * e.height,
                        width: region.width * e.width, height: region.height * e.height).integral.intersection(e)
        let cropped = finished.cropped(to: px)
        guard px.width >= 1, px.height >= 1, let cg = EditRenderer.cgImage(cropped) else { return nil }
        let rect = CGRect(x: (px.minX - e.minX) / e.width, y: 1 - (px.maxY - e.minY) / e.height,
                          width: px.width / e.width, height: px.height / e.height)
        return (cg, rect, Scopes.measure(cropped, zoom: scopeZoom))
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
            var s = showingOriginal ? opened.withBase(opened.baseExposure, from: EditSettings()) : settings
            if tool == .crop { s.crop = .full }
            let allowDecode = !dragging
            let zoom = scopeZoom
            let cache = self.cache
            let longEdge = Self.previewLongEdge
            let region = tool == .crop ? Self.wholePicture : visible
            let peopleMask = people.mask, mask = showMask && tool == .people
            let result = await Background.decode {
                cache.render(source, settings: s, allowDecode: allowDecode, longEdge: longEdge, scopeZoom: zoom,
                             scopeRegion: region, people: peopleMask, showMask: mask)
            }
            if let result {
                analysis = result.analysis
                preview = UIImage(cgImage: result.image)
                vectorTrace = result.scopes?.vectorImage()
                waveformTrace = result.scopes?.waveformImage()
            }
        }
        rendering = false
    }

    /// Long edge of the preview decode, in pixels: about the screen's.
    static let previewLongEdge = EditAnalysis.decodeLongEdge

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

extension EditSettings {
    /// `other` with this edit's base exposure (Reset keeps the brightness match).
    func withBase(_ base: Double, from other: EditSettings) -> EditSettings {
        var s = other
        s.baseExposure = base
        return s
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
        let analysis: EditAnalysis?
    }

    private var decoded: CIImage?
    private var decodedWith: EditSettings?
    private var url: URL?
    /// Measured from `decoded` when first needed.
    private var analysis: EditAnalysis?
    private let lock = NSLock()

    func render(_ source: EditRenderer.Source, settings s: EditSettings, allowDecode: Bool,
                longEdge: Double, scopeZoom: Double, scopeRegion r: CGRect, people: PeopleMask?,
                showMask: Bool) -> Result? {
        lock.lock()
        defer { lock.unlock() }
        let needsDecode = decoded == nil || url != source.url || decodedWith.map { !Self.sameDecode($0, s) } ?? true
        if needsDecode, allowDecode || decoded == nil {
            let scale = longEdge / max(source.size.width, source.size.height)
            guard let image = try? EditRenderer.decode(source, settings: s, scale: scale),
                  // Rendered into memory once, so later passes don't re-decode the RAW.
                  let cg = EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBAh,
                                                              colorSpace: EditRenderer.linearSRGB)
            else { return nil }
            decoded = CIImage(cgImage: cg)
            decodedWith = s
            url = source.url
            analysis = nil
        }
        guard let decoded, let decodedWith else { return nil }
        if analysis == nil, EditAnalysis.isNeeded(for: s) {
            analysis = EditAnalysis.analyze(decoded: decoded, settings: decodedWith)
        }
        analysis?.people = people
        let base = Self.sameDecode(decodedWith, s)
            ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
        let finished = EditRenderer.finish(base, settings: s, analysis: analysis)
        var shown = finished
        if showMask, let people {
            // Straightened and cropped like the picture so it lines up.
            let overlay = EditRenderer.geometry(EditRenderer.maskOverlay(people, guide: base), settings: s)
            shown = overlay.composited(over: finished)
        }
        guard let image = EditRenderer.cgImage(shown) else { return nil }
        // Scopes of what's on screen only.
        let e = finished.extent
        let visible = CGRect(x: e.minX + r.minX * e.width, y: e.minY + (1 - r.maxY) * e.height,
                             width: r.width * e.width, height: r.height * e.height).integral.intersection(e)
        let measured = visible.width >= 2 && visible.height >= 2 ? finished.cropped(to: visible) : finished
        return Result(image: image, scopes: Scopes.measure(measured, zoom: scopeZoom), analysis: analysis)
    }

    private static func sameDecode(_ a: EditSettings, _ b: EditSettings) -> Bool {
        a.exposure == b.exposure && a.baseExposure == b.baseExposure && a.temperature == b.temperature && a.tint == b.tint
    }
}
