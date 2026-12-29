import CoreImage
import Foundation

/// The editor's sharp zoomed-in render: part of the finished picture at up to full resolution.
/// Decoding the RAW is nearly all of its cost, so it holds the decode around the area on
/// screen: a change that doesn't touch the decode (a film stock, any slider but Exposure,
/// white balance and noise) only runs the finish again. Panning past what it holds decodes
/// again. The masks laid over it are held with it (`HeldMaps`), so after the first render an
/// edit doesn't make them again. Blocking; one caller at a time (the editor's RAW queue).
///
/// Holds up to `capacity` decodes, the last used first: two lets two pictures with different
/// decodes (an edit and Before beside it) render in turn without decoding over each other.
public final class ZoomedRender: @unchecked Sendable {
    /// A decode around an area, in memory, placed in the whole decode's extent, with the masks
    /// over it (`HeldMaps`).
    /// `placed`: the removals' fills it has in (`EditSettings.placedPatches`, when decoded).
    private struct Held {
        let settings: EditSettings, scale: Double, extent: CGRect, rect: CGRect, image: CIImage, placed: [String], maps: HeldMaps
        /// Where our detail develops the decode (`Source.developsDetail`), the file's light
        /// around the same part, `image` developed from.
        let light: EditRenderer.DecodedLight?
    }
    /// The decodes held, the last used first.
    private var held: [Held] = []
    /// The finished picture without sharpening (`SharpeningMap`) around the last area mapped, in
    /// memory: `rect` (pixels of `extent`, the finished picture's) rendered with `settings`
    /// (`SharpeningMap.decodedWithoutSharpening`). It stays while any sharpening slider moves.
    private struct Plain {
        let settings: EditSettings, scale: Double, hasMasks: Bool, placed: [String], extent: CGRect, rect: CGRect, image: CIImage
    }
    private var plain: Plain?
    /// Plain pictures made (tests).
    private(set) var plainPictures = 0
    /// How many decodes are held (at least one); lowered, the extra go at the next decode.
    var capacity = 1

    /// Around the area, room for the finish's widest reach (halation's blur, about 2.7 % of the
    /// long edge at three sigma; Clarity and local tone, about 2 %), as a fraction of the long edge.
    static let margin = 0.05
    /// RAW decodes made: the file read (tests).
    private(set) var decodes = 0

    public init() {}

    /// Thrown between stages (reading the file, developing, before the finish) once
    /// `isCurrent` says a newer render is wanted: Core Image can't stop a draw already on the
    /// GPU, so a stale render gives way at the next stage instead.
    public struct Abandoned: Error {}

    /// `region` (normalized, top-left origin, in the finished picture) rendered at `scale`
    /// (of the full-resolution finished picture), with the pixel rect it covers in the
    /// returned image's extent. As `EditRenderer.render` otherwise.
    /// `note`: what went wrong and was worked round (a black decode), for the editor's log.
    public func render(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double, region: CGRect,
                       analysis: EditAnalysis?, masks: EditMasks?, sharpeningMap: Bool = false,
                       isCurrent: () -> Bool = { true }, note: (String) -> Void = { _ in }) throws -> (image: CIImage, rect: CGRect) {
        let decoded = try decode(source, settings: s, scale: scale, region: region, isCurrent: isCurrent, note: note)
        guard isCurrent() else { throw Abandoned() }
        // Building the finish draws any masks not held yet (`HeldMaps`).
        let built = ContinuousClock.now, madeBefore = decoded.maps.made
        var finished = try EditRenderer.$heldMaps.withValue(decoded.maps) {
            try EditRenderer.render(source, decoded: decoded.image, settings: s, analysis: analysis, masks: masks)
        }
        note("finish built \(PhotoEngine.ms(since: built)) ms (maps made: \(decoded.maps.made - madeBefore))")
        if sharpeningMap {
            finished = SharpeningMap.compose(sharpened: finished, plain: try plainPicture(
                source, settings: s, scale: scale, region: region, extent: finished.extent, maps: decoded.maps,
                analysis: analysis, masks: masks, isCurrent: isCurrent, note: note))
        }
        let e = finished.extent
        return (finished, region.denormalized(in: e).integral.intersection(e))
    }

    /// `s` finished without sharpening (`SharpeningMap`) around `region`, in memory: held
    /// (`plain`) while only sharpening changes, else made from a decode of its own (not held),
    /// finished with the edit's own decode settings, so the analysis given still fits.
    /// `extent`: the finished picture's.
    private func plainPicture(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double, region: CGRect,
                              extent: CGRect, maps: HeldMaps, analysis: EditAnalysis?, masks: EditMasks?,
                              isCurrent: () -> Bool, note: (String) -> Void) throws -> CIImage {
        let settings = SharpeningMap.decodedWithoutSharpening(s, source: source)
        let rect = region.denormalized(in: extent).integral.intersection(extent)
        let placed = s.placedPatches
        if let p = plain, p.settings == settings, p.scale == scale, p.hasMasks == (masks != nil), p.placed == placed,
           p.extent == extent, p.rect.contains(rect) {
            return p.image
        }
        let decoded = try decode(source, settings: settings, scale: scale, region: region, note: note, holding: false)
        guard isCurrent() else { throw Abandoned() }
        let finished = try EditRenderer.$heldMaps.withValue(HeldMaps(readingFrom: maps)) {
            try EditRenderer.render(source, decoded: decoded.image, settings: SharpeningMap.finishedWithoutSharpening(s),
                                    analysis: analysis, masks: masks)
        }
        let image = try Self.inMemory(finished, rect: rect, extent: extent, source: source)
        plain = Plain(settings: settings, scale: scale, hasMasks: masks != nil, placed: placed, extent: extent, rect: rect, image: image)
        plainPictures += 1
        return image
    }

    /// The decode for `s` at `scale`, right (in memory) around the part `region` shows, and
    /// stretched from its edges beyond it; with the masks held over it. Where our detail develops
    /// it (`Source.developsDetail`), it's developed from the file's light held around the same
    /// part (`EditRenderer.decodeLight`), so a change to our noise reduction, sharpening or
    /// Exposure above the decoder's doesn't read the file again.
    /// `holding` false: made for one render, and not kept.
    private func decode(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double,
                        region: CGRect, isCurrent: () -> Bool = { true }, note: (String) -> Void, holding: Bool = true) throws -> Held {
        // Before decoding: a fill that comes meanwhile is put in again at the next render. One
        // decoded before a removal's fill was here (fetched from the store) isn't reused.
        let placed = s.placedPatches
        if let i = held.firstIndex(where: { h in
            h.scale == scale && h.settings.sameDecode(as: s) && h.placed == placed && h.rect.contains(Self.needed(region, settings: s, extent: h.extent))
        }) {
            let hit = held.remove(at: i)
            held.insert(hit, at: 0)
            note(hit.rect.size == hit.extent.size ? "held whole frame" : "held area")
            return hit
        }
        let developing = source.developsDetail
        let lightFrom = !developing ? nil : held.first(where: { h in
            h.light != nil && h.scale == scale && EditRenderer.sameLight(h.settings, s, source: source)
                && h.rect.contains(Self.needed(region, settings: s, extent: h.extent))
        })
        var light = lightFrom.map { ($0.extent, $0.rect, $0.light!) }
        let made: (extent: CGRect, rect: CGRect, image: CIImage)
        guard isCurrent() else { throw Abandoned() }
        if let (extent, rect, kept) = light {
            let developing = ContinuousClock.now
            made = (extent, rect, try Self.inMemory(Self.developed(kept, source: source, settings: s), rect: rect, extent: extent, source: source))
            note("develop \(PhotoEngine.ms(since: developing)) ms")
        } else {
            // On the iPhone, Core Image now and then gives back an all-black picture from the
            // full-resolution RAW (docs/render-spike.md, "Black frames"): never held. Decoded once
            // more; black again, this render fails (the preview shows instead).
            var found: (extent: CGRect, rect: CGRect, image: CIImage)?
            for attempt in 0..<2 {
                let full: CIImage
                var decodedLight: EditRenderer.DecodedLight?
                let reading = ContinuousClock.now
                if developing {
                    decodedLight = try EditRenderer.decodeLight(source, settings: s, scale: scale)
                    full = decodedLight!.image
                } else {
                    full = try EditRenderer.decode(source, settings: s, scale: scale)
                }
                decodes += 1
                let extent = full.extent
                let rect = Self.needed(region, settings: s, extent: extent)
                guard !rect.isEmpty, let cg = EditRenderer.context.createCGImage(full, from: rect, format: .RGBAh,
                                                                                 colorSpace: EditRenderer.linearSRGB)
                else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
                if !Self.isBlack(cg) {
                    note("read file \(PhotoEngine.ms(since: reading)) ms")
                    let image = Self.placed(cg, rect: rect, extent: extent)
                    if let decodedLight {
                        let kept = EditRenderer.DecodedLight(image: image, scale: decodedLight.scale)
                        light = (extent, rect, kept)
                        // Given way to a newer render: the light is held first (developed only
                        // when it's drawn), so the newer render develops from it.
                        guard isCurrent() else {
                            if holding {
                                hold(Held(settings: s, scale: scale, extent: extent, rect: rect,
                                          image: Self.developed(kept, source: source, settings: s), placed: placed,
                                          maps: HeldMaps(rect: rect), light: kept))
                            }
                            throw Abandoned()
                        }
                        let developing = ContinuousClock.now
                        found = (extent, rect, try Self.inMemory(Self.developed(kept, source: source, settings: s),
                                                                 rect: rect, extent: extent, source: source))
                        note("develop \(PhotoEngine.ms(since: developing)) ms")
                    } else {
                        found = (extent, rect, image)
                    }
                    break
                }
                note(attempt == 0 ? "zoomed decode black: decoding again" : "zoomed decode black again: not shown")
            }
            guard let found else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
            made = found
        }
        // Developed again from the held light with only RAW Sharpening or Exposure changed: its
        // masks are kept (~100 ms on a Mac's full-size area). They follow the guide, which
        // sharpening moves by a pixel at most (the same pixels on DSCF1013); noise reduction
        // smooths it, so a change to that makes them again.
        let keptMaps = lightFrom.flatMap {
            $0.placed == placed && Self.sameSmoothing($0.settings, s, source: source) ? $0.maps : nil
        }
        let maps = keptMaps ?? HeldMaps(rect: made.rect)
        note(lightFrom == nil ? "decoded" : keptMaps == nil ? "developed from held light, masks made" : "developed from held light, masks kept")
        let new = Held(settings: s, scale: scale, extent: made.extent, rect: made.rect, image: made.image, placed: placed,
                       maps: maps, light: light?.2)
        if holding { hold(new) }
        return new
    }

    /// `h` held first: it replaces the same decode of another area (panned away from), else the least used.
    private func hold(_ h: Held) {
        held = [h] + held.filter { !($0.scale == h.scale && $0.settings.sameDecode(as: h.settings)) }.prefix(max(capacity, 1) - 1)
    }

    /// The most `holdWhole` may hold: 1 GB (a 16 MP frame at full size takes about 0.4 GB; a
    /// 40 MP one, about 1 GB, isn't held whole).
    var wholeLimit = 1 << 30

    /// The whole finished picture (the crop's part of the frame) held for `s` at `scale`, with its
    /// masks, so a render of any part of it is finish-only: after a zoomed render is shown (the
    /// area it decoded, widened), or before the first zoom. Nothing if already held, or past
    /// `wholeLimit`. Reads the file (on a RAF on LibRaw, unless its light is held whole).
    func holdWhole(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double,
                   analysis: EditAnalysis?, masks: EditMasks?, isCurrent: () -> Bool = { true }) throws {
        let whole = PhotoEngine.wholePicture, placed = s.placedPatches
        let sameScale = held.filter { $0.scale == scale }
        if sameScale.contains(where: { h in
            h.settings.sameDecode(as: s) && h.placed == placed && h.rect.contains(Self.needed(whole, settings: s, extent: h.extent))
        }) { return }
        // Not past `wholeLimit`: the decode and its light (16 bytes a pixel on LibRaw), and the
        // masks as many bytes a pixel as over a held area (else up to 8).
        let pixels = Double(source.size.width * source.size.height) * scale * scale
        let maskBytes = sameScale.first.map { Double($0.maps.bytes) / Double(max($0.rect.width * $0.rect.height, 1)) } ?? 8
        guard pixels * (16 + maskBytes) <= Double(wholeLimit) else { return }
        // Building the finish makes every map it holds (`HeldMaps.map` draws as it's asked), so
        // nothing needs drawing; it replaces any area held of the same decode (`decode`).
        _ = try render(source, settings: s, scale: scale, region: whole, analysis: analysis, masks: masks, isCurrent: isCurrent)
    }

    /// Whether `a` and `b` develop with the same noise reduction (luminance and colour), whatever
    /// their RAW Sharpening.
    private static func sameSmoothing(_ a: EditSettings, _ b: EditSettings, source: EditRenderer.Source) -> Bool {
        let x = a.noise ?? source.tunedNoise, y = b.noise ?? source.tunedNoise
        return x?.luminance == y?.luminance && x?.color == y?.color
    }

    /// `light` developed (`EditRenderer.developed`), with the edit's removals put in.
    private static func developed(_ light: EditRenderer.DecodedLight, source: EditRenderer.Source, settings s: EditSettings) -> CIImage {
        EditRenderer.withRemovals(EditRenderer.developed(light, source: source, settings: s), source: source, settings: s)
    }

    /// `image`'s `rect` rendered into memory, placed in `extent` (`placed`).
    static func inMemory(_ image: CIImage, rect: CGRect, extent: CGRect, source: EditRenderer.Source) throws -> CIImage {
        guard let cg = EditRenderer.context.createCGImage(image, from: rect, format: .RGBAh, colorSpace: EditRenderer.linearSRGB)
        else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
        return placed(cg, rect: rect, extent: extent)
    }

    /// `cg` (the pixels of `rect`) where they sit in `extent`, stretched from its edges beyond.
    private static func placed(_ cg: CGImage, rect: CGRect, extent: CGRect) -> CIImage {
        CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .clampedToExtent().cropped(to: extent)
    }

    /// Whether `image` is all black (nothing over 1/255 in a 16 × 16 draw): what Core Image's
    /// black frames give back.
    static func isBlack(_ image: CGImage) -> Bool {
        guard let px = thumbnail(image) else { return false }
        for i in stride(from: 0, to: px.count, by: 4) where max(px[i], px[i + 1], px[i + 2]) > 1 { return false }
        return true
    }

    /// The picture's mean brightness, 0…1, from a 16 × 16 draw (alpha ignored): a black frame
    /// reads 0. Nil if it couldn't be drawn. For the editor's render log.
    public static func meanBrightness(_ image: CGImage) -> Double? {
        guard let px = thumbnail(image) else { return nil }
        var sum = 0
        for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
        return Double(sum) / Double(16 * 16 * 3 * 255)
    }

    /// `image` drawn at 16 × 16, RGBX 8-bit (device RGB). Nil if it couldn't be drawn.
    private static func thumbnail(_ image: CGImage) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: 16 * 16 * 4)
        let drawn = px.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        return drawn ? px : nil
    }

    /// Bytes the held decodes, their light and their masks take (a light or masks shared by
    /// two decodes, developed from one light, counted once).
    var heldBytes: Int {
        var seen = Set<ObjectIdentifier>()
        return held.reduce(0) { total, h in
            let pixels = Int(h.rect.width) * Int(h.rect.height)
            let light = h.light.map { seen.insert(ObjectIdentifier($0.image)).inserted ? 8 * pixels : 0 } ?? 0
            return total + 8 * pixels + light + (seen.insert(ObjectIdentifier(h.maps)).inserted ? h.maps.bytes : 0)
        } + (plain.map { Int($0.rect.width) * Int($0.rect.height) * 8 } ?? 0)
    }
    /// Masks made over the decode last used (tests).
    var mapsMade: Int { held.first?.maps.made ?? 0 }
    /// The masks over the decode last used (tests: whether two decodes share them).
    var lastMaps: AnyObject? { held.first?.maps }

    /// Lets go of the held decodes and their masks.
    func release() {
        held = []
        plain = nil
    }

    /// The pixels of the decode (`extent`) that the finished picture's `region` shows, with the
    /// margin: straighten, crop, mirror and quarter turns undone.
    static func needed(_ region: CGRect, settings s: EditSettings, extent: CGRect) -> CGRect {
        let corners = [CGPoint(x: region.minX, y: region.minY), CGPoint(x: region.maxX, y: region.minY),
                       CGPoint(x: region.minX, y: region.maxY), CGPoint(x: region.maxX, y: region.maxY)]
            .map { EditRenderer.decodedPoint($0, settings: s, size: extent.size, cropShown: true) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        let normalized = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        let m = margin * max(extent.width, extent.height)
        return normalized.denormalized(in: extent).insetBy(dx: -m, dy: -m).integral.intersection(extent)
    }
}
