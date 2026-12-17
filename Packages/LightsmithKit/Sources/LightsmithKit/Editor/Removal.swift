import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Something taken out of the photo (docs/REMOVE-PLAN.md): the area marked, and the fill made
/// for it (`RemovalFill`), put into the decoded light before anything else renders
/// (`EditRenderer.decode`), so every later edit applies over it as over the rest.
public struct Removal: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// Selected as an object (Vision), as Select Object does.
        case object
        /// Painted with the brush, exactly.
        case brushed
    }

    public var id: UUID
    public var kind: Kind
    /// What was marked, at the reference size (as a brush's pixels, `MaskBrush`): what's filled
    /// again (Fill Again, or after noise reduction changes).
    public var area: MaskFile
    /// The fill; nil before it's made.
    public var patch: RemovalPatch?
    /// Shown (the list's eye), or kept but not rendered, to compare.
    public var shown: Bool

    public init(id: UUID = UUID(), kind: Kind, area: MaskFile, patch: RemovalPatch? = nil, shown: Bool = true) {
        (self.id, self.kind, self.area, self.patch, self.shown) = (id, kind, area, patch, shown)
    }

    /// Its share of the photo, from its area's pixels; nil while they aren't here.
    public var coverage: Double? {
        guard let plane = DrawnMasks.shared.plane(area), plane.depth == .uint8, plane.width * plane.height > 0 else { return nil }
        let sum = plane.data.reduce(0) { $0 + Int($1) }
        return Double(sum) / 255 / Double(plane.width * plane.height)
    }

    /// Its share as the list shows it ("<1%", "12%"), or "" while its pixels aren't here.
    public var coverageText: String { coverage.map { EditMasks.percent($0) } ?? "" }

    /// Whether it changes the picture: shown and filled.
    public var renders: Bool { shown && patch != nil }

    /// Its fill was made at noise reduction other than `noise`: it keeps the noise it was filled
    /// with (step 1: plain on a wall at ISO 2500), so it's filled again.
    public func needsFillAgain(noise: EditSettings.Noise?) -> Bool {
        patch.map { $0.noise != noise } ?? false
    }

    /// Its area's pixels, to fill again; nil if they aren't here (`DrawnMasks`).
    public var areaPlane: MaskPlane? { DrawnMasks.shared.plane(area) }
}

/// A removal being marked in the editors' draw mode (docs/REMOVE-PLAN.md): an object selected
/// (Vision, as Select Object does) and what's brushed, both at the reference size; its area is
/// the two together. Shown tinted red (`overlay`), not in a mask's colour.
public struct RemovalDraft: Equatable, Sendable {
    /// The object's selection's id (Vision's selecting and the strokes follow it), and the
    /// brush's: kept, so the overlay is the same from render to render.
    public let id: UUID
    public let brushID: UUID
    public var selected = MaskSelected()
    public var brush = MaskBrush()

    public init() { (id, brushID) = (UUID(), UUID()) }

    private var files: [MaskFile] { [selected.file, brush.file].compactMap { $0 }.filter { !$0.isEmpty } }

    public var isEmpty: Bool { files.isEmpty }

    /// An object if one's selected (brushing may add its shadow), else brushed.
    public var kind: Removal.Kind { selected.file.map { !$0.isEmpty } == true ? .object : .brushed }

    /// The area marked: its file (the selection's or the brush's, or a new one of the two
    /// together, kept in `DrawnMasks`, with its PNG to save) and its pixels. Nil when nothing's
    /// marked or its pixels aren't here.
    public func area() -> (file: MaskFile, png: Data?, plane: MaskPlane)? {
        let files = self.files
        let planes = files.compactMap { DrawnMasks.shared.plane($0) }
        guard planes.count == files.count, let first = planes.first else { return nil }
        guard planes.count > 1 else { return (files[0], nil, first) }
        guard planes.allSatisfy({ $0.depth == .uint8 && $0.width == first.width && $0.height == first.height }) else { return nil }
        var union = first
        union.data = planes.dropFirst().reduce(first.data) { Data(zip($0, $1.data).map(max)) }
        guard let (file, png) = DrawnMasks.shared.keep(union) else { return nil }
        return (file, png, union)
    }

    /// The area tinted over the picture; nil while nothing's marked.
    public var overlay: MaskOverlay? {
        guard !isEmpty else { return nil }
        var layer = Mask(MaskSelection(id: id, source: .selected(selected)))
        layer.selections.append(MaskSelection(id: brushID, source: .brush(brush)))
        return MaskOverlay(removing: layer)
    }
}

/// A removal's fill: LaMa's fill of a square crop round the area, in the decode's light at the
/// model's size (512 px: it has no more detail than that), saved as a half-float OpenEXR file of
/// the photo named by its content; and its feathered hole over the crop, at up to 1024 px, an
/// 8-bit file as a brush's pixels are. Renders scale the fill to the crop and blend it in with
/// the hole; the rest of the crop (the "ring") stays the decode's own.
///
/// When exposure or white balance change after the fill, each channel of the patch is scaled by
/// the decode now over the decode then, averaged over the ring (docs/REMOVE-PLAN.md, step 1: a
/// real re-decode isn't one colour transform at high ISO, so the patch matches what's round it).
public struct RemovalPatch: Codable, Equatable, Sendable {
    /// Hex SHA-256 of the EXR: its file's name without ".exr".
    public var hash: String
    /// The feathered hole over the crop (1 inside, 0 in the ring), at the crop's size or 1024 px.
    public var hole: MaskFile
    /// The crop's top-left corner and side, in pixels of the full-resolution decode (top-left
    /// origin, before crop, straighten and quarter turns).
    public var x: Int
    public var y: Int
    public var side: Int
    /// The full-resolution decode's width, to place the crop in a decode of any scale.
    public var width: Int
    /// The ring's light when filled: each channel's mean over the crop (at the model's size) with
    /// the hole's pixels counted as 0 (`RemovalPatches.ringLight`).
    public var ring: [Double]
    /// The noise reduction the decode had when filled.
    public var noise: EditSettings.Noise?

    public var fileName: String { "\(hash).exr" }

    /// The crop in a decode of `extent` (Core Image's bottom-left origin).
    func rect(in extent: CGRect) -> CGRect { Self.rect(x: x, y: y, side: side, width: width, in: extent) }

    /// A crop at `x`, `y` (top-left origin) `side` across in a full-resolution decode `width`
    /// across, in a decode of `extent` of it.
    static func rect(x: Int, y: Int, side: Int, width: Int, in extent: CGRect) -> CGRect {
        let k = extent.width / Double(width)
        return CGRect(x: extent.minX + Double(x) * k, y: extent.maxY - Double(y + side) * k,
                      width: Double(side) * k, height: Double(side) * k)
    }
}

/// The removals' EXR files this app has, by hash, for renders to read: the library puts in the
/// ones an edit names before it renders (`LightsmithLibrary.loadDrawn`), the fill each one it makes.
/// The holes go in `DrawnMasks`, as brushes' pixels do.
public final class RemovalPatches: @unchecked Sendable {
    public static let shared = RemovalPatches()

    private let lock = NSLock()
    /// EXRs and their pictures, the most recently used last, up to `bytesKept` of EXR: one let go
    /// is read again from the library when it's next needed.
    private var kept: [(hash: String, exr: Data, image: CIImage)] = []
    private var bytes = 0
    private let bytesKept: Int

    public init(bytesKept: Int = 96 << 20) { self.bytesKept = bytesKept }

    public func has(_ hash: String) -> Bool { lock.withLock { kept.contains { $0.hash == hash } } }

    /// `hash`'s EXR as saved; false if it isn't a picture.
    @discardableResult
    public func add(_ hash: String, exr: Data) -> Bool {
        guard let image = CIImage(data: exr, options: [.colorSpace: EditRenderer.linearSRGB]) else { return false }
        lock.withLock {
            if let i = kept.firstIndex(where: { $0.hash == hash }) { bytes -= kept.remove(at: i).exr.count }
            kept.append((hash, exr, image))
            bytes += exr.count
            while bytes > bytesKept, kept.count > 1 { bytes -= kept.removeFirst().exr.count }
        }
        return true
    }

    /// `hash`'s picture (its origin 0, the model's size), or nil if it isn't here.
    func image(_ hash: String) -> CIImage? {
        lock.withLock {
            guard let i = kept.firstIndex(where: { $0.hash == hash }) else { return nil }
            let k = kept.remove(at: i)
            kept.append(k)
            return k.image
        }
    }

    /// The ring: 1 where `hole` is 0, else 0.
    static func ring(_ hole: CIImage) -> CIImage {
        EditRenderer.channelMatrix(hole, scale: SIMD3(repeating: -255), bias: SIMD3(repeating: 1)).applyingFilter("CIColorClamp")
    }

    /// `light` times the ring, averaged over `rect`: a one-pixel picture.
    static func ringLight(_ light: CIImage, ring: CIImage, over rect: CGRect) -> CIImage {
        let masked = light.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: ring])
        return masked.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
    }

    /// `decoded` (a decode of `source` with the edit `settings`, at any scale) with its removals'
    /// patches put in, each matched to the light round it (`gains`). One whose files aren't here
    /// is left out.
    static func apply(_ decoded: CIImage, source: EditRenderer.Source, settings: EditSettings) -> CIImage {
        let gains = shared.gains(source, settings: settings, plain: decoded)
        return settings.renderedPatches.reduce(decoded) { out, p in gains[p.hash].map { place(p, over: out, gain: $0) } ?? out }
    }

    /// `image` (a picture of the photo in other light than a decode's, as the scene model's input)
    /// with `patches` put in, each scaled to the ring's light in `image` itself, the ones before
    /// it in. One whose files aren't here is left out.
    static func applyMatched(_ image: CIImage, patches: [RemovalPatch]) -> CIImage {
        var out = AutoAdjust.Scene.held(image)
        for (n, p) in patches.enumerated() {
            guard let g = gain(of: p, in: out) else { continue }
            let placed = place(p, over: out, gain: g)
            // Held while a later ring reads it; the last is the caller's to render.
            out = n < patches.count - 1 ? AutoAdjust.Scene.held(placed) : placed
        }
        return out
    }

    /// `p`'s gain per channel in `image` (held: its ring is read): the ring's light there over
    /// when filled. Nil if its hole isn't here or the light doesn't measure.
    private static func gain(of p: RemovalPatch, in image: CIImage) -> [Double]? {
        guard let mask = holeMask(p, in: image.extent) else { return nil }
        let average = ringLight(image, ring: ring(mask), over: p.rect(in: image.extent))
        let px = EditRenderer.rgbaFloats(average, bounds: average.extent, colorSpace: EditRenderer.linearSRGB)
        guard px.count >= 3 else { return nil }
        let g = (0..<3).map { c in Double(px[c]) / max(p.ring[c], 1e-6) }
        return g.allSatisfy({ $0.isFinite && $0 > 0 }) ? g : nil
    }

    /// `p`'s fill laid over `decoded`, scaled per channel by `gain`; `decoded` if its files aren't here.
    private static func place(_ p: RemovalPatch, over decoded: CIImage, gain g: [Double]) -> CIImage {
        let extent = decoded.extent
        guard let stored = shared.image(p.hash), let mask = holeMask(p, in: extent) else { return decoded }
        let rect = p.rect(in: extent)
        let patch = stored.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: rect.width / stored.extent.width, kCIInputAspectRatioKey: 1])
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        return EditRenderer.channelMatrix(patch, scale: SIMD3(g[0], g[1], g[2])).cropped(to: rect)
            .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: decoded, kCIInputMaskImageKey: mask])
            .cropped(to: extent)
    }

    /// `p`'s hole scaled to its crop in a decode of `extent`; nil if it isn't here.
    private static func holeMask(_ p: RemovalPatch, in extent: CGRect) -> CIImage? {
        guard let hole = DrawnMasks.shared.image(p.hole) else { return nil }
        let rect = p.rect(in: extent)
        let k = rect.width / hole.extent.width
        return hole.transformed(by: CGAffineTransform(scaleX: k, y: k).concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }

    /// Each rendered patch's gain per channel (by its hash) for a decode with `settings`: the
    /// ring's light now over then. Measured once per decode's settings (exposure, white balance,
    /// noise, the removals) on a decode at the analysis size, the patches before it put in, and
    /// kept: as plain numbers, not a reduction in every render's graph (Core Image gave back black
    /// for a 2926 px crop's ring averaged inside a full-resolution JPEG's render). `plain`, the
    /// decode without them, is measured on when it's at that size.
    func gains(_ source: EditRenderer.Source, settings: EditSettings, plain: CIImage? = nil) -> [String: [Double]] {
        let key = MeasurementKey(decodedWith: settings)
        if let kept = lock.withLock({ gainsKept.first { $0.key == key && $0.url == source.url }?.gains }) { return kept }
        let rendered = settings.renderedPatches
        let here = rendered.map { image($0.hash) != nil && DrawnMasks.shared.has($0.hole) }
        var gains: [String: [Double]] = [:]
        guard here.contains(true) else { return gains }
        let scale = source.scale(forLongEdge: EditAnalysis.decodeLongEdge)
        var small: CIImage
        if let plain, abs(max(plain.extent.width, plain.extent.height) - max(source.size.width, source.size.height) * scale) < 1 {
            small = plain
        } else {
            var s = settings
            s.removals = []
            guard let decoded = try? EditRenderer.decodeLinear(source, settings: s, scale: scale) else { return gains }
            small = decoded
        }
        // Held: each ring below reads it.
        small = AutoAdjust.Scene.held(small)
        for (n, p) in rendered.enumerated() where here[n] {
            guard let g = Self.gain(of: p, in: small) else { continue }
            gains[p.hash] = g
            // The ones after it are measured with it in, as they were filled.
            if n < rendered.count - 1 { small = AutoAdjust.Scene.held(Self.place(p, over: small, gain: g)) }
        }
        // Not kept while a file is missing: measured again once it's here.
        guard !here.contains(false) else { return gains }
        lock.withLock {
            gainsKept.removeAll { $0.key == key && $0.url == source.url }
            gainsKept.append((source.url, key, gains))
            if gainsKept.count > 8 { gainsKept.removeFirst() }
        }
        return gains
    }

    /// Gains measured (`gains`), the latest last.
    private var gainsKept: [(url: URL, key: MeasurementKey, gains: [String: [Double]])] = []
}
