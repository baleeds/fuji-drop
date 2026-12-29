import CoreGraphics
import CoreImage
import Foundation

/// One photo's editing engine, shared by the iPhone's and the Mac's editors: the preview held in
/// memory, the last pictures, the sharp zoomed-in area, the Stock tool's thumbnails, and the
/// photo's `PhotoReading` (masks, faces, Auto's scene).
///
/// Platform-neutral: pictures come back as `CGImage`. Blocking: call from a background queue
/// (`Background.editor`; `renderDetail` on `Background.editorRAW`). Thread-safe: renders take
/// turns (one lock), the zoomed area has its own, so a preview never waits for a full-resolution
/// decode.
///
/// **Sizes.** The preview decode is made at `previewLongEdge`, which the caller sets from its
/// view (1500 px on the iPhone; 3000–5000 on a Mac). The analysis (Dehaze, local Highlights and
/// Shadows) is always measured from a decode at `EditAnalysis.decodeLongEdge`, whatever the
/// preview's size, so it, Auto and the masks match the iPhone's exactly. At 1500 px the preview
/// and the analysis share one decode (the reading's, when the settings decode the same).
///
/// **A function of the settings.** An exact render (`RenderRequest.allowDecode`) depends only
/// on the source, the settings, the masks and the analysis, which comes from the settings' decode.
/// While a slider drags (`allowDecode` false) the held decode is adjusted instead of decoding
/// again (`EditRenderer.approximate`); the exact picture follows when the drag ends.
public final class PhotoEngine: @unchecked Sendable {
    public let source: EditRenderer.Source
    /// Whether the photo decodes from its LibRaw backing (`LibRawBacking.backing`) here: made
    /// once it existed. An engine made before decodes the RAF itself.
    public let decodesBacking: Bool
    /// What's measured of the photo, shared by the preview, the thumbnails, Masks, Auto and
    /// saving.
    public let reading: PhotoReading

    /// `baseExposure`: the edit's (`EditSettings.baseExposure`), for the reading's fixed decode.
    public init(source: EditRenderer.Source, baseExposure: Double,
                previewLongEdge: Double = EditAnalysis.decodeLongEdge) {
        self.source = source
        decodesBacking = LibRawBacking.backing(for: source.url) != nil
        reading = PhotoReading(source, baseExposure: baseExposure)
        _previewLongEdge = Self.validLongEdge(previewLongEdge)
    }

    /// For a photo opened with `reading` already made.
    public init(reading: PhotoReading, previewLongEdge: Double = EditAnalysis.decodeLongEdge) {
        source = reading.source
        decodesBacking = LibRawBacking.backing(for: source.url) != nil
        self.reading = reading
        _previewLongEdge = Self.validLongEdge(previewLongEdge)
    }

    deinit { reading.cancel() }

    // MARK: Requests

    /// A preview render: the settings, and what the picture should show.
    public struct RenderRequest: @unchecked Sendable {
        public var settings: EditSettings
        /// The interactive shortcuts (`EditRenderer.Quality`), while a slider drags.
        public var quality: EditRenderer.Quality
        /// May decode the RAW again. False while a slider drags: the held decode is adjusted.
        public var allowDecode: Bool
        public var masks: EditMasks?
        /// Show Mask's tint for this target.
        public var overlay: MaskOverlay?
        /// The part of the finished picture on screen (normalized, top-left origin); the scopes
        /// measure only this.
        public var scopeRegion: CGRect
        public var scopeZoom: Double
        /// Measure the scopes (vectorscope and waveform).
        public var scopes: Bool
        /// Marks the render as one the user waits for (`EnginePriority`): background measuring
        /// gives way to it. False for renders made ahead (`preload`).
        public var interactive: Bool
        /// Show what sharpening adds (`SharpeningMap`) in place of the picture.
        public var sharpeningMap: Bool
        /// An overlay made is kept for the next ask (`renderOverlay`). False for one made aside
        /// (Claude's measures), so the editor's own isn't put out of the cache.
        public var keepsOverlay = true

        public init(settings: EditSettings, quality: EditRenderer.Quality = .exact, allowDecode: Bool = true,
                    masks: EditMasks? = nil, overlay: MaskOverlay? = nil, scopeRegion: CGRect = PhotoEngine.wholePicture,
                    scopeZoom: Double = 1, scopes: Bool = true, interactive: Bool = true, sharpeningMap: Bool = false) {
            self.settings = settings
            self.quality = quality
            self.allowDecode = allowDecode
            self.masks = masks
            self.overlay = overlay
            self.scopeRegion = scopeRegion
            self.scopeZoom = scopeZoom
            self.scopes = scopes
            self.interactive = interactive
            self.sharpeningMap = sharpeningMap
        }
    }

    public struct RenderResult: @unchecked Sendable {
        /// The finished picture at the preview's size, 8-bit Display P3.
        public let image: CGImage
        public let vectorTrace: CGImage?
        public let waveformTrace: CGImage?
        /// The picture's histogram (the part on screen), when the scopes were measured.
        public let histogram: Scopes.Histogram?
        /// The analysis the picture used (for the decode it came from), if it needed one; for
        /// the zoomed area and saving (`EditAnalysis.matches`).
        public let analysis: EditAnalysis?
        /// The request's quality: a slider's frame or the exact picture.
        public let quality: EditRenderer.Quality
        /// Where the time went, for the editor's log: "cached", or the build (analysis, masks,
        /// the finish), the draw and the scopes, in ms.
        public let timing: String
    }

    public struct DetailResult: @unchecked Sendable {
        /// The visible area at up to full resolution, 8-bit Display P3.
        public let image: CGImage
        /// What it covers, normalized in the finished picture (pixel-rounded).
        public let rect: CGRect
        public let vectorTrace: CGImage?
        public let waveformTrace: CGImage?
        public let histogram: Scopes.Histogram?
        /// Holds the whole frame at this render's zoom, after it's shown (`Widening`).
        public let widening: Widening
    }

    /// After a zoomed render is shown: holds the whole frame for the zoomed area
    /// (`ZoomedRender.holdWhole`), so pans at that zoom are finish-only; about 0.4 GB for a 16 MP
    /// frame at full size (the Mac's; the iPhone holds the area). Made by `renderDetail` with its
    /// own settings and scale, so it can't be asked for another; the caller picks when and where
    /// it runs.
    public struct Widening: @unchecked Sendable {
        fileprivate weak var engine: PhotoEngine?
        fileprivate let settings: EditSettings, scale: Double, analysis: EditAnalysis?, masks: EditMasks?

        /// Blocking, on the queue `renderDetail` runs on: about 350 ms on a Mac at full size.
        /// Nothing if a newer render is wanted (`isCurrent`), the engine is gone, or the edit
        /// changed since.
        public func run(isCurrent: () -> Bool) {
            guard let engine else { return }
            engine.detailLock.lock()
            defer { engine.detailLock.unlock() }
            guard isCurrent() else { return }
            try? engine.zoomed.holdWhole(engine.source, settings: settings, scale: scale, analysis: analysis, masks: masks,
                                         isCurrent: isCurrent)
            engine.updateDetailBytes()
        }
    }

    /// Before the first zoom: the whole frame held at full size (`ZoomedRender.holdWhole`), so
    /// zooming to 100 % anywhere is finish-only. The Mac's, once the photo's picture is shown and
    /// the editor has been still a moment; about 0.4 GB for a 16 MP frame. Nothing if a newer
    /// render is wanted (`isCurrent`). Blocking, on `renderDetail`'s queue: about half a second.
    public func prepareFullSize(settings s: EditSettings, analysis: EditAnalysis?, masks: EditMasks?, isCurrent: () -> Bool) {
        detailLock.lock()
        defer { detailLock.unlock() }
        guard isCurrent() else { return }
        zoomed.capacity = heldDecodes
        try? zoomed.holdWhole(source, settings: s, scale: 1, analysis: analysis, masks: masks, isCurrent: isCurrent)
        updateDetailBytes()
    }

    public static let wholePicture = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Whole milliseconds since `start`, for timing notes.
    public static func ms(since start: ContinuousClock.Instant) -> Int { ms(ContinuousClock.now - start) }

    /// `d` in whole milliseconds.
    public static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: Preview size

    /// The preview decode's long edge, in pixels. Changing it decodes again at the next render
    /// that may decode; until then the held decode is resampled to it.
    public var previewLongEdge: Double {
        get { lock.withLock { _previewLongEdge } }
        set {
            lock.withLock {
                let edge = Self.validLongEdge(newValue)
                guard edge != _previewLongEdge else { return }
                _previewLongEdge = edge
                recent = []
                plain = nil
                updatePreviewBytes()
            }
        }
    }

    private static func validLongEdge(_ edge: Double) -> Double { max(64, edge.rounded()) }

    /// How many RAW decodes are held, for the preview and for the zoomed area each (1 or 2), the
    /// last used first. Two when pictures with different decodes show together (an edit and
    /// Before beside it), so rendering one doesn't decode over the other; one otherwise, as each
    /// takes hundreds of MB. Never waits for a render: lowered, the extra decode goes at the
    /// next decode (or `releaseMemory`).
    public var heldDecodes: Int {
        get { capacityLock.withLock { _heldDecodes } }
        set { capacityLock.withLock { _heldDecodes = min(max(newValue, 1), 2) } }
    }
    private let capacityLock = NSLock()
    private var _heldDecodes = 1

    // MARK: Rendering

    /// The finished picture for `request`, with its scopes. Nil if the RAW won't decode (or a
    /// drag asked before anything was decoded and it couldn't decode).
    public func render(_ request: RenderRequest) -> RenderResult? {
        request.interactive ? EnginePriority.interactive { renderLocked(request) } : renderLocked(request)
    }

    private func renderLocked(_ request: RenderRequest) -> RenderResult? {
        lock.lock()
        defer { lock.unlock() }
        let s = request.settings
        guard let (decoded, decodedWith) = previewDecode(for: s, allowDecode: request.allowDecode) else { return nil }

        let key = Key(settings: s, quality: request.quality, overlay: request.overlay, hasMasks: request.masks != nil,
                      sharpeningMap: request.sharpeningMap)
        let picture: (image: CGImage, measured: CIImage)
        // A slider's frames on their own GPU queue (`EditRenderer.interactiveContext`).
        let drawing = request.quality == .interactive ? EditRenderer.interactiveContext : EditRenderer.context
        var timing = "cached"
        if let hit = recent.first(where: { $0.key == key }) {
            picture = (hit.image, hit.measured)
        } else {
            let built = ContinuousClock.now
            // Measured from the decode the picture comes from (while a drag approximates, the
            // held one's), as the finish expects.
            let analysis = EditAnalysis.isNeeded(for: s) ? analysisLocked(forDecode: decodedWith) : nil
            let base = decodedWith.sameDecode(as: s)
                ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
            // The masks held with the decode (`HeldMaps`). A drag that approximates another decode
            // from it reads them too (masks are baked over the reference decode, not this one), so
            // its frames fit none; it adds none, since a map made over the approximation would
            // follow its guide. A resized decode lays its own.
            let entry = held.first { $0.image === decoded }
            let maps = base === decoded ? entry?.maps
                : base.extent == decoded.extent ? entry.map { HeldMaps(readingFrom: $0.maps) } : nil
            let (finished, guide) = EditRenderer.$quality.withValue(request.quality) {
                EditRenderer.$heldMaps.withValue(maps) {
                    EditRenderer.finishWithGuide(base, settings: s, analysis: analysis, masks: request.masks,
                                                 noise: source.frameNoise, keepGuide: request.overlay != nil)
                }
            }
            var shown = finished
            var madeMap = false
            if request.sharpeningMap, let plain = plainPicture(s, like: base, maps: maps, analysis: analysis, request: request) {
                shown = SharpeningMap.compose(sharpened: finished, plain: plain)
                madeMap = true
            } else if let overlay = request.overlay, let tint = overlay.tint(request.masks ?? .unmeasured, guide: guide) {
                // Straightened and cropped like the picture so it lines up.
                shown = EditRenderer.geometry(tint, settings: s).composited(over: finished)
            }
            let drawn = ContinuousClock.now
            guard let image = EditRenderer.cgImage(shown, rect: shown.extent, context: drawing) else { return nil }
            timing = "build \(Self.ms(since: built) - Self.ms(since: drawn)), draw \(Self.ms(since: drawn))"
            // Scopes read the rendered picture, not a second pass through the chain, unless it
            // carries the mask tint or is the sharpening map: then the photo's.
            picture = (image, request.overlay != nil || madeMap ? finished : CIImage(cgImage: image))
            // A map asked for but not made (mid-drag, nothing to develop it from) isn't kept as
            // the map.
            if madeMap == request.sharpeningMap {
                recent = [(key, picture.image, picture.measured)] + recent.prefix(1)
                updatePreviewBytes()
            }
        }

        var traces: (CGImage?, CGImage?) = (nil, nil)
        var histogram: Scopes.Histogram?
        if request.scopes {
            // Scopes of what's on screen only.
            let e = picture.measured.extent
            var visible = request.scopeRegion.denormalized(in: e).integral.intersection(e)
            // A tiny area (a swatch marked zoomed far in) is still measured, at 2 px at least,
            // rather than the whole picture.
            if !visible.isNull, visible.width < 2 || visible.height < 2 {
                visible = visible.insetBy(dx: min(0, visible.width - 2) / 2, dy: min(0, visible.height - 2) / 2)
                    .integral.intersection(e)
            }
            let region = visible.width >= 2 && visible.height >= 2 ? picture.measured.cropped(to: visible) : picture.measured
            let measuring = ContinuousClock.now
            let scopes = Scopes.measure(region, zoom: request.scopeZoom, context: drawing)
            traces = (scopes?.vectorImage(), scopes?.waveformImage())
            histogram = scopes?.histogram
            timing += ", scopes \(Self.ms(since: measuring))"
        }
        return RenderResult(image: picture.image, vectorTrace: traces.0, waveformTrace: traces.1, histogram: histogram,
                            analysis: heldAnalyses.first { $0.matches(decodedWith) }, quality: request.quality,
                            timing: timing)
    }

    /// The request's overlay (`RenderRequest.overlay`) alone: transparent where it shows nothing,
    /// straightened and cropped as the picture `render` makes for the same settings, so the editors
    /// lay it over that picture as a layer of its own. Made from the held decode and the masks,
    /// not the edit: Show Mask going on or off, or a brush stroke's moves, don't render the
    /// picture again. Nil without an overlay, or when nothing's decoded and the request may not.
    public func renderOverlay(_ request: RenderRequest) -> CGImage? {
        guard let overlay = request.overlay else { return nil }
        let work = { () -> CGImage? in
            self.lock.lock()
            defer { self.lock.unlock() }
            let s = request.settings
            guard let (decoded, decodedWith) = self.previewDecode(for: s, allowDecode: request.allowDecode) else { return nil }
            let key = OverlayKey(overlay: overlay, decode: ObjectIdentifier(decoded), hasMasks: request.masks != nil,
                                 geometry: OverlayKey.Geometry(s), tone: overlay.toneMap == nil ? nil : s)
            if let kept = self.overlayKept, kept.key == key { return kept.image }
            // The guide as the picture's finish makes it (at the decode's own Exposure: an overlay
            // during an Exposure drag shows the decode held, as the masks follow it).
            let fixed = abs(decodedWith.exposure) > 0.001
                ? decoded.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -decodedWith.exposure]) : decoded
            let guide = EditRenderer.maskGuide(fixed).insertingIntermediate(cache: false)
            let maps = self.held.first { $0.image === decoded }?.maps
            let tint = EditRenderer.$quality.withValue(request.quality) {
                EditRenderer.$heldMaps.withValue(maps) {
                    // Show Tone Map follows the edit (its key holds the settings), from the decode's analysis.
                    if let view = overlay.toneMap {
                        return EditRenderer.toneMap(view, decoded: decoded, decodedWith: decodedWith, settings: s,
                                                    analysis: self.analysisLocked(forDecode: decodedWith),
                                                    masks: request.masks ?? .unmeasured, guide: guide, source: self.source)
                    }
                    return overlay.tint(request.masks ?? .unmeasured, guide: guide)
                }
            }
            // The picture's place: its geometry over the decode's extent.
            let placed = EditRenderer.geometry(CIImage.clear.cropped(to: guide.extent), settings: s).extent
            let shown = tint.map { EditRenderer.geometry($0, settings: s) } ?? CIImage.clear.cropped(to: placed)
            let drawing = request.quality == .interactive ? EditRenderer.interactiveContext : EditRenderer.context
            guard let image = EditRenderer.cgImage(shown.cropped(to: placed), rect: placed, context: drawing) else { return nil }
            if request.keepsOverlay { self.overlayKept = (key, image) }
            return image
        }
        return request.interactive ? EnginePriority.interactive(work) : work()
    }

    /// What an overlay depends on: the overlay (its masks' parts as they are), the decode it's
    /// laid over, and the picture's geometry. Not the rest of the edit, but for Show Tone Map.
    private struct OverlayKey: Equatable {
        struct Geometry: Equatable {
            let crop: EditSettings.Crop, straighten: Double, vertical: Double, horizontal: Double, focal35: Double
            let rotation: Int, mirrored: Bool
            let lensDistortion: Double, distortionProfile: LensDistortion.Profile?
            init(_ s: EditSettings) {
                (crop, straighten, vertical, horizontal, focal35) = (s.crop, s.straighten, s.vertical, s.horizontal, s.focal35)
                (rotation, mirrored) = (s.rotation, s.mirrored)
                (lensDistortion, distortionProfile) = (s.lensDistortion, s.distortionProfile)
            }
        }
        let overlay: MaskOverlay, decode: ObjectIdentifier, hasMasks: Bool, geometry: Geometry
        /// Show Tone Map's: the whole edit (it shows what the tone sliders do).
        let tone: EditSettings?
    }
    /// The last overlay made (a slider dragged under Show Mask doesn't make it again).
    private var overlayKept: (key: OverlayKey, image: CGImage)?

    /// `s` finished with no sharpening (`SharpeningMap`), from a decode at the preview's size
    /// (developed from the held light, on a RAF on LibRaw), held (`plain`) until something
    /// other than sharpening changes. Nil if it can't be made without decoding while the request
    /// may not, or `base` isn't at that size (resampled mid-drag). Lock held.
    ///
    /// `analysis` (the picture's) isn't in the key: it's measured at `EditAnalysis.decodeLongEdge`,
    /// below half scale, where RAW Sharpening isn't applied (`LibRawBacking.detail`), so a change
    /// to it alone measures the same.
    private func plainPicture(_ s: EditSettings, like base: CIImage, maps: HeldMaps?, analysis: EditAnalysis?,
                              request: RenderRequest) -> CIImage? {
        let decoding = SharpeningMap.decodedWithoutSharpening(s, source: source)
        let key = Key(settings: decoding, quality: request.quality, overlay: nil, hasMasks: request.masks != nil,
                      sharpeningMap: false)
        if let plain, plain.key == key, plain.decodeExtent == base.extent { return plain.image }
        guard let decoded = decodeLocked(decoding, longEdge: _previewLongEdge, decoding: request.allowDecode),
              decoded.extent == base.extent
        else { return nil }
        let reading = maps.map { HeldMaps(readingFrom: $0) }
        let finished = EditRenderer.$quality.withValue(request.quality) {
            EditRenderer.$heldMaps.withValue(reading) {
                EditRenderer.finishWithGuide(decoded, settings: SharpeningMap.finishedWithoutSharpening(s), analysis: analysis,
                                             masks: request.masks, noise: source.frameNoise, keepGuide: false).0
            }
        }
        let image = AutoAdjust.Scene.held(finished)
        plain = (key, decoded.extent, image)
        plainPictures += 1
        updatePreviewBytes()
        return image
    }

    /// The analysis for `s` (measured from its decode at `EditAnalysis.decodeLongEdge`), or nil
    /// if `s` doesn't need one. Kept for the decode it was measured from. Blocking.
    public func analysis(for s: EditSettings) -> EditAnalysis? {
        guard EditAnalysis.isNeeded(for: s) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return analysisLocked(forDecode: s)
    }

    /// The analysis for a decode with `settings`: the reading's, a held preview decode's when
    /// it's at the analysis size, or a decode of its own at that size. Lock held.
    private func analysisLocked(forDecode settings: EditSettings) -> EditAnalysis? {
        if let held = heldAnalyses.first(where: { $0.matches(settings) }) { return held }
        var made: EditAnalysis?
        if reading.settings.sameDecode(as: settings) {
            made = try? reading.analysis
        }
        if made == nil, let preview = held.first(where: { $0.settings.sameDecode(as: settings)
                                                            && $0.longEdge == EditAnalysis.decodeLongEdge }) {
            made = EditAnalysis.analyze(decoded: preview.image, settings: preview.settings, skipsDetail: source.analysisSkipsDetail)
        }
        if made == nil, let decoded = decodeLocked(settings, longEdge: EditAnalysis.decodeLongEdge) {
            // Held in memory (half float) like the preview's and the reading's decodes, so the
            // analysis is the same at every preview size.
            made = EditAnalysis.analyze(decoded: decoded, settings: settings, skipsDetail: source.analysisSkipsDetail)
            analysisDecodes += 1
        }
        if let made { heldAnalyses = [made] + heldAnalyses.prefix(1) }
        return made
    }

    /// The held decode as `s`'s light, shrunk to `longEdge` and rendered into memory: for the
    /// Stock tool's thumbnails, so they don't decode the RAW again. Decodes first if nothing has.
    public func thumbnailLight(settings s: EditSettings, longEdge: CGFloat) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let (decoded, decodedWith) = previewDecode(for: s, allowDecode: false) else { return nil }
        let light = decodedWith.sameDecode(as: s)
            ? decoded : EditRenderer.approximate(decoded, decodedWith: decodedWith, as: s, source: source)
        let k = longEdge / max(light.extent.width, light.extent.height)
        let small = light.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
        guard let cg = EditRenderer.context.createCGImage(small, from: small.extent.integral, format: .RGBAh,
                                                          colorSpace: EditRenderer.linearSRGB) else { return nil }
        return CIImage(cgImage: cg)
    }

    /// The Stock tool's pictures: `settings` through each of `choices`, keyed by
    /// `StockChoice.id`, from the small light (`thumbnailLight`), side by side. No masks or local
    /// tone: too small to matter.
    public func stockThumbnails(settings s: EditSettings, choices: [StockChoice], longEdge: CGFloat = 200) -> [String: CGImage] {
        guard let light = thumbnailLight(settings: s, longEdge: longEdge) else { return [:] }
        let images = UnsafeMutableBufferPointer<CGImage?>.allocate(capacity: choices.count)
        images.initialize(repeating: nil)
        defer { images.deallocate() }
        let noise = source.frameNoise
        DispatchQueue.concurrentPerform(iterations: choices.count) { i in
            images[i] = EditRenderer.cgImage(EditRenderer.finish(light, settings: choices[i].applied(to: s), noise: noise))
        }
        var out: [String: CGImage] = [:]
        for (choice, cg) in zip(choices, images) {
            if let cg { out[choice.id] = cg }
        }
        return out
    }

    // MARK: Zoomed in

    /// The finished picture's `region` (normalized, top-left origin) at about `longEdge` px on
    /// its long side, or full resolution if that's less: the sharp zoomed-in area, from the
    /// full-resolution RAW (held around the area, `ZoomedRender`). `isCurrent` is asked once
    /// it's this render's turn: false skips it (a newer one is wanted). Nil if skipped or the RAW
    /// won't decode. `analysis` and `masks` as `EditRenderer.render` takes them.
    ///
    /// Never all black: Core Image now and then gives back a black picture from the
    /// full-resolution RAW on the iPhone (docs/render-spike.md, "Black frames"), which drawn over
    /// the preview showed as a black square. A black one is rendered again from a fresh decode;
    /// black twice, nil (the preview shows). `note` hears about each, for the editor's log.
    ///
    /// The scopes measure `scopeRegion` (normalized in the finished picture) if given, else the
    /// whole of `region`; none if `scopeRegion` isn't within the area rendered.
    public func renderDetail(settings s: EditSettings, region: CGRect, longEdge: Double = 1600,
                             analysis: EditAnalysis?, masks: EditMasks?, scopeRegion: CGRect? = nil,
                             scopeZoom: Double = 1, scopes: Bool = true, sharpeningMap: Bool = false,
                             isCurrent: () -> Bool = { true }, note: (String) -> Void = { _ in }) -> DetailResult? {
        detailLock.lock()
        defer { detailLock.unlock() }
        guard isCurrent() else { return nil }
        return EnginePriority.interactive {
            let full = s.finishedSize(of: source.size)
            let regionLong = max(region.width * full.width, region.height * full.height)
            // Within 10 % of full size is full size: at 100 % the visible area's rounding and the
            // view's margins ask for 0.97–0.999, which would miss what's held at full size
            // (`prepareFullSize`) and read the file again.
            let fitting = longEdge / max(regionLong, 1)
            let scale = fitting >= 0.9 ? 1 : fitting
            note(String(format: "scale %.3f", fitting))
            var made: (cg: CGImage, rect: CGRect)?
            for attempt in 0..<2 {
                zoomed.capacity = heldDecodes
                let finished: CIImage, px: CGRect
                do {
                    (finished, px) = try zoomed.render(source, settings: s, scale: scale, region: region, analysis: analysis,
                                                       masks: masks, sharpeningMap: sharpeningMap, isCurrent: isCurrent, note: note)
                } catch is ZoomedRender.Abandoned {
                    updateDetailBytes()
                    note("abandoned: a newer render is wanted")
                    return nil
                } catch { break }
                updateDetailBytes()
                // The last stage that can be skipped: nobody wants it any more.
                guard isCurrent() else { note("abandoned before the draw"); return nil }
                let drawn = ContinuousClock.now
                guard px.width >= 1, px.height >= 1, let cg = EditRenderer.cgImage(finished, rect: px) else { break }
                note("draw \(Self.ms(since: drawn)) ms")
                if !ZoomedRender.isBlack(cg) {
                    made = (cg, px.normalized(in: finished.extent))
                    break
                }
                note(attempt == 0 ? "zoomed render black: rendering again from a fresh decode" : "zoomed render black again: not shown")
                zoomed.release()
                updateDetailBytes()
            }
            guard let (cg, rect) = made else { return nil }
            // Scopes read the rendered pixels rather than running the chain again.
            var measured: Scopes?
            let scopesStart = ContinuousClock.now
            defer { if scopes { note("scopes \(Self.ms(since: scopesStart)) ms") } }
            if scopes {
                let rendered = CIImage(cgImage: cg)
                if let scopeRegion {
                    // The whole finished picture at the rendered pixels' scale, and the rendered
                    // pixels placed where they sit in it.
                    let full = CGRect(x: 0, y: 0, width: CGFloat(cg.width) / rect.width, height: CGFloat(cg.height) / rect.height)
                    let at = rect.denormalized(in: full).origin
                    let placed = rendered.transformed(by: CGAffineTransform(translationX: at.x, y: at.y))
                    let area = scopeRegion.denormalized(in: full).integral
                    // Only if the area is all (to a pixel or two) within what was rendered.
                    let inside = area.intersection(placed.extent)
                    if inside.width >= 2, inside.height >= 2,
                       inside.width >= area.width - 2, inside.height >= area.height - 2 {
                        measured = Scopes.measure(placed.cropped(to: inside), zoom: scopeZoom)
                    }
                } else {
                    measured = Scopes.measure(rendered, zoom: scopeZoom)
                }
            }
            return DetailResult(image: cg, rect: rect, vectorTrace: measured?.vectorImage(),
                                waveformTrace: measured?.waveformImage(), histogram: measured?.histogram,
                                widening: Widening(engine: self, settings: s, scale: scale, analysis: analysis, masks: masks))
        }
    }

    // MARK: Ahead of need

    /// The preview decode at `longEdge` (a Mac's zoomed preview) made ahead and held beside the
    /// one shown, with its masks drawn, so zooming in neither reads the file nor makes masks
    /// (Dec 14: that took 2 s and slowed the sharp area beside it). Kept while `longEdge` is in
    /// `keptPreviewEdges`. Nothing if already held or `isCurrent` says no; gives way to
    /// interactive renders. Blocking: call on `Background.prime`.
    public func preparePreview(longEdge: Double, settings s: EditSettings, masks: EditMasks?, isCurrent: () -> Bool) {
        EnginePriority.background {
            EnginePriority.yield()
            lock.lock()
            defer { lock.unlock() }
            let edge = Self.validLongEdge(longEdge), placed = s.placedPatches
            guard isCurrent(), !held.contains(where: { $0.longEdge == edge && $0.settings.sameDecode(as: s) && $0.placed == placed }),
                  let decoded = decodeLocked(s, longEdge: edge)
            else { return }
            let entry = HeldPreview(image: decoded, settings: s, longEdge: edge, placed: placed, maps: HeldMaps(rect: decoded.extent))
            held = held.filter { $0.longEdge != edge } + [entry]
            previewDecodes += 1
            // Building the finish draws every map it holds (`HeldMaps.map`); the picture itself
            // isn't drawn.
            let analysis = EditAnalysis.isNeeded(for: s) ? analysisLocked(forDecode: s) : nil
            _ = EditRenderer.$heldMaps.withValue(entry.maps) {
                EditRenderer.finishWithGuide(decoded, settings: s, analysis: analysis, masks: masks,
                                             noise: source.frameNoise, keepGuide: false)
            }
            updatePreviewBytes()
        }
    }

    /// Preview sizes kept held beside the one shown (a Mac's fitted and zoomed sizes), the last
    /// decode at each: switching between them (zooming in and out) doesn't decode again.
    /// Never waits for a render (`capacityLock`, as `heldDecodes`).
    public var keptPreviewEdges: Set<Double> {
        get { capacityLock.withLock { _keptPreviewEdges } }
        set { capacityLock.withLock { _keptPreviewEdges = Set(newValue.map(Self.validLongEdge)) } }
    }
    private var _keptPreviewEdges: Set<Double> = []

    /// Gets the photo ready to show with `settings` before it's opened (paging through a day):
    /// decodes the preview, renders the exact picture (so the first render is a cache hit) and
    /// measures `prime`'s pieces, giving way to interactive renders. Blocking: call on
    /// `Background.prime`.
    public func preload(settings: EditSettings, prime pieces: [PhotoReading.Piece] = []) {
        EnginePriority.background {
            EnginePriority.yield()
            _ = render(RenderRequest(settings: settings, scopes: false, interactive: false))
            if !pieces.isEmpty { reading.prime(pieces, yielding: true) }
        }
    }

    // MARK: Memory

    /// Roughly what this engine holds in memory, in bytes: the preview decode (half float), the
    /// last pictures, the zoomed-in area's decode, and the reading's decode and picture. Never
    /// waits for a render.
    public var memoryCost: Int {
        costLock.withLock { previewBytes + detailBytes } + reading.heldBytes
    }

    /// Lets go of the decodes and pictures (they're made again when next needed). The reading's
    /// measurements stay. Waits for a render under way.
    public func releaseMemory() {
        lock.withLock {
            held = []
            lights = []
            recent = []
            plain = nil
            updatePreviewBytes()
        }
        releaseDetail()
    }

    /// Lets go of the zoomed-in decodes only (the whole frame `prepareFullSize` holds, and its
    /// masks): for a photo no longer on screen, whose preview stays for paging back. Waits for a
    /// sharp render under way.
    public func releaseDetail() {
        detailLock.withLock {
            zoomed.release()
            updateDetailBytes()
        }
    }

    /// Detail lock held.
    private func updateDetailBytes() {
        let bytes = zoomed.heldBytes
        costLock.withLock { detailBytes = bytes }
    }

    /// Masks made over the held preview decode (`HeldMaps`), for tests.
    var previewMapsMade: Int { lock.withLock { held.first?.maps.made ?? 0 } }

    /// Preview decodes made (RAW decodes, or the reading's decode taken up), for tests.
    public var decodes: Int { lock.withLock { previewDecodes } }
    /// Lights read from the file on a RAF on LibRaw, for tests.
    var lightDecodeCount: Int { lock.withLock { lightDecodes } }
    /// Decodes made only to measure an analysis (the preview wasn't at its size), for tests.
    var analysisDecodeCount: Int { lock.withLock { analysisDecodes } }

    // MARK: Storage

    private let lock = NSLock()
    private var _previewLongEdge: Double
    /// A preview decode in memory (linear half floats), what it was decoded with, the long edge
    /// it was decoded for, and the masks over it, made by the first render that needs each.
    /// `placed`: the removals' fills it has in (`EditSettings.placedPatches`, when decoded).
    private struct HeldPreview {
        let image: CIImage, settings: EditSettings, longEdge: Double, placed: [String], maps: HeldMaps
    }
    /// The preview decodes held (up to `heldDecodes`), the last used first.
    private var held: [HeldPreview] = []
    /// Where our detail develops the decode (`Source.developsDetail`), the file's light the held
    /// decodes were developed from
    /// (`EditRenderer.decodeLight`), the last used first: a change to our noise reduction,
    /// sharpening or Exposure above the decoder's develops again from it without reading the file.
    private struct HeldLight {
        let settings: EditSettings, longEdge: Double, light: EditRenderer.DecodedLight
    }
    private var lights: [HeldLight] = []
    /// Lights read from the file (`heldLight`), for tests.
    private var lightDecodes = 0
    /// The analyses for the last two decodes that needed one, the last first: a drag's held decode
    /// and the one a zoomed render held still mid-drag measured (`analysis(for:)`).
    private var heldAnalyses: [EditAnalysis] = []
    private var previewDecodes = 0
    private var analysisDecodes = 0

    /// What a picture depends on besides the decode. A picture with the same key is reused when
    /// only the scope region or zoom changed (panning, zooming).
    private struct Key: Equatable {
        let settings: EditSettings
        /// An interactive picture is never reused as the exact one.
        let quality: EditRenderer.Quality
        let overlay: MaskOverlay?
        let hasMasks: Bool
        let sharpeningMap: Bool
    }
    /// The last two pictures, newest first: with and without a mask tint, so Show Mask toggled
    /// back and forth costs one render, not two.
    private var recent: [(key: Key, image: CGImage, measured: CIImage)] = []
    /// The last plain picture (`plainPicture`), in memory. Keyed on the settings with every
    /// sharpening off, so it stays while any sharpening slider moves: the map then costs the
    /// picture's render and a compose, not a second develop and finish.
    private var plain: (key: Key, decodeExtent: CGRect, image: CIImage)?
    /// Plain pictures made (tests).
    private(set) var plainPictures = 0

    private let detailLock = NSLock()
    private let zoomed = ZoomedRender()
    /// The zoomed area's plain pictures made (`ZoomedRender.plainPictures`, tests).
    var zoomedPlainPictures: Int { detailLock.withLock { zoomed.plainPictures } }
    /// The zoomed area's file reads (`ZoomedRender.decodes`, tests).
    var zoomedDecodes: Int { detailLock.withLock { zoomed.decodes } }

    /// What `memoryCost` reports, kept apart so asking never waits for a render.
    private let costLock = NSLock()
    private var previewBytes = 0
    private var detailBytes = 0

    /// The held decode for `s`, decoding (when `allowDecode`, or nothing's held) if it isn't
    /// `s`'s decode at the preview's size. Without decoding, a held decode at another size is
    /// resampled to it. Lock held.
    private func previewDecode(for s: EditSettings, allowDecode: Bool) -> (CIImage, EditSettings)? {
        let target = _previewLongEdge
        // Before decoding: a fill that comes meanwhile is put in again at the next render.
        let placed = s.placedPatches
        if allowDecode, held.contains(where: { $0.settings.sameDecode(as: s) && $0.placed != placed }) {
            // Decoded before a removal's fill was here (or after it was let go): not that
            // decode any more, nor what was measured or rendered from it.
            held.removeAll { $0.settings.sameDecode(as: s) && $0.placed != placed }
            heldAnalyses.removeAll { $0.matches(s) }
            recent = []
            plain = nil
        }
        if let i = held.firstIndex(where: { $0.longEdge == target && $0.settings.sameDecode(as: s) }) {
            let hit = held.remove(at: i)
            held.insert(hit, at: 0)
            return (hit.image, hit.settings)
        }
        // Not decoding (a drag): the held decode closest to `s`'s, as `approximate` adjusts
        // exposure and white balance from it but not noise reduction. Not merely the last used:
        // with two held, that can be another picture's (Before beside the edit).
        // One at the preview's size first, if its noise is `s`'s: resampling another loses its
        // held masks, so they'd be made again every frame.
        func distance(_ h: HeldPreview) -> Int {
            Self.decodeDistance(h.settings, s) + (h.longEdge == target ? 0 : 4)
        }
        if !allowDecode, let held = held.min(by: { distance($0) < distance($1) }) {
            // Noise can't be approximated, but on a RAF on LibRaw it's developed from the held
            // light (no file read), so a noise or sharpening drag shows the real thing.
            if held.settings.noise != s.noise, let exact = decodeLocked(s, longEdge: target, decoding: false) {
                replaceHeld((exact, s, target), placed: placed)
                return (exact, s)
            }
            guard held.longEdge != target else { return (held.image, held.settings) }
            let e = held.image.extent
            let k = target / max(e.width, e.height)
            let resized = held.image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1])
            return (resized, held.settings)
        }
        if target == EditAnalysis.decodeLongEdge, reading.settings.sameDecode(as: s), let image = try? reading.decoded {
            // Already held in memory; measured by (and for) everyone sharing the reading.
            replaceHeld((image, reading.settings, target), placed: placed)
            return (image, reading.settings)
        }
        guard let decoded = decodeLocked(s, longEdge: target) else { return nil }
        replaceHeld((decoded, s, target), placed: placed)
        return (decoded, s)
    }

    /// `s`'s decode (`EditRenderer.decode`) at `longEdge`, rendered into memory once, so later
    /// passes don't decode the RAW again; held the way the reading holds its decode. Where our
    /// detail develops it (`Source.developsDetail`), developed from the held light (`heldLight`),
    /// reading the file only if none fits (and `decoding`). Nil if it won't decode. Lock held.
    private func decodeLocked(_ s: EditSettings, longEdge: Double, decoding: Bool = true) -> CIImage? {
        let image: CIImage
        if source.developsDetail {
            guard let light = heldLight(for: s, longEdge: longEdge, decoding: decoding) else { return nil }
            image = EditRenderer.withRemovals(EditRenderer.developed(light, source: source, settings: s), source: source, settings: s)
        } else {
            guard decoding, let decoded = try? EditRenderer.decode(source, settings: s, scale: source.scale(forLongEdge: longEdge))
            else { return nil }
            image = decoded
        }
        guard !image.extent.isEmpty, !image.extent.isInfinite else { return nil }
        return AutoAdjust.Scene.held(image)
    }

    /// The file's light for `s` at `longEdge` (`EditRenderer.decodeLight`), in memory: held, or
    /// decoded now if `decoding`. Lock held.
    private func heldLight(for s: EditSettings, longEdge: Double, decoding: Bool) -> EditRenderer.DecodedLight? {
        if let i = lights.firstIndex(where: { $0.longEdge == longEdge && EditRenderer.sameLight($0.settings, s, source: source) }) {
            let hit = lights.remove(at: i)
            lights.insert(hit, at: 0)
            return hit.light
        }
        guard decoding, let decoded = try? EditRenderer.decodeLight(source, settings: s, scale: source.scale(forLongEdge: longEdge)),
              !decoded.image.extent.isEmpty, !decoded.image.extent.isInfinite
        else { return nil }
        let light = EditRenderer.DecodedLight(image: AutoAdjust.Scene.held(decoded.image), scale: decoded.scale)
        // The preview's (one or two) and the analysis's.
        lights = [HeldLight(settings: s, longEdge: longEdge, light: light)] + lights.prefix(heldDecodes)
        lightDecodes += 1
        updatePreviewBytes()
        return light
    }

    /// How far a decode with `a` is from one with `b`: noise first (it can't be approximated),
    /// then white balance, then exposure. 0 for the same decode.
    private static func decodeDistance(_ a: EditSettings, _ b: EditSettings) -> Int {
        (a.noise == b.noise ? 0 : 4) + (a.temperature == b.temperature && a.tint == b.tint ? 0 : 2)
            + (a.baseExposure + a.exposure == b.baseExposure + b.exposure ? 0 : 1)
    }

    private func replaceHeld(_ new: (image: CIImage, settings: EditSettings, longEdge: Double), placed: [String]) {
        let entry = HeldPreview(image: new.image, settings: new.settings, longEdge: new.longEdge, placed: placed,
                                maps: HeldMaps(rect: new.image.extent))
        // The least used goes, and any held at another size (it's never used again as it is),
        // but for the last one at 1500 px or less below a bigger decode: an iPhone zoomed in
        // drags at 1500 px with its masks (`previewDecode`), about 20 MB with them.
        // And the last at each of `keptPreviewEdges` (a Mac's fitted and zoomed sizes).
        var kept: [HeldPreview] = [], keptEdges: Set<Double> = [new.longEdge]
        let keep = keptPreviewEdges
        for h in held where !keptEdges.contains(h.longEdge) {
            let small = new.longEdge > EditAnalysis.decodeLongEdge && h.longEdge <= EditAnalysis.decodeLongEdge
            if small || keep.contains(h.longEdge) {
                kept.append(h)
                keptEdges.insert(h.longEdge)
            }
        }
        held = [entry] + held.filter { $0.longEdge == new.longEdge }.prefix(heldDecodes - 1) + kept
        recent = []
        previewDecodes += 1
        updatePreviewBytes()
    }

    /// `memoryCost`'s share for the preview, from what's held now. Lock held.
    private func updatePreviewBytes() {
        var bytes = held.reduce(0) { $0 + Self.bytes($1.image.extent, perPixel: 8) + $1.maps.bytes }
            + lights.reduce(0) { $0 + Self.bytes($1.light.image.extent, perPixel: 8) }
        for r in recent { bytes += r.image.bytesPerRow * r.image.height }
        if let plain { bytes += Self.bytes(plain.image.extent, perPixel: 8) }
        costLock.withLock { previewBytes = bytes }
    }

    private static func bytes(_ extent: CGRect, perPixel: Int) -> Int {
        guard extent.width.isFinite, extent.height.isFinite else { return 0 }
        return Int(extent.width) * Int(extent.height) * perPixel
    }
}

/// A generation number shared with a background queue: the newest request wins, older ones
/// skip their work when it's their turn.
public final class LatestGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    public init() {}
    public func set(_ v: Int) { lock.withLock { value = v } }
    public func get() -> Int { lock.withLock { value } }
}
