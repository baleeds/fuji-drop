import CoreImage
import Foundation

/// The editor's sharp zoomed-in render: part of the finished picture at up to full resolution.
/// Decoding the RAW is nearly all of its cost, so it holds the decode around the area on
/// screen: a change that doesn't touch the decode (a film stock, any slider but Exposure,
/// white balance and noise) only runs the finish again. Panning past what it holds decodes
/// again. The masks laid over it are held with it (`HeldMaps`), so after the first render an
/// edit doesn't make them again. Blocking; one caller at a time (the editor's RAW queue).
public final class ZoomedRender: @unchecked Sendable {
    /// The decode around the last area, in memory, placed in the whole decode's extent.
    /// With the masks over it (`HeldMaps`).
    private var held: (settings: EditSettings, scale: Double, extent: CGRect, rect: CGRect, image: CIImage, maps: HeldMaps)?

    /// Around the area, room for the finish's widest reach (halation's blur, about 2.7 % of the
    /// long edge at three sigma; Clarity and local tone, about 2 %), as a fraction of the long edge.
    static let margin = 0.05
    /// RAW decodes made (tests).
    private(set) var decodes = 0

    public init() {}

    /// `region` (normalized, top-left origin, in the finished picture) rendered at `scale`
    /// (of the full-resolution finished picture), with the pixel rect it covers in the
    /// returned image's extent. As `EditRenderer.render` otherwise.
    /// `note`: what went wrong and was worked round (a black decode), for the editor's log.
    public func render(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double, region: CGRect,
                       analysis: EditAnalysis?, masks: EditMasks?,
                       note: (String) -> Void = { _ in }) throws -> (image: CIImage, rect: CGRect) {
        let decoded = try decode(source, settings: s, scale: scale, region: region, note: note)
        let finished = try EditRenderer.$heldMaps.withValue(held?.maps) {
            try EditRenderer.render(source, decoded: decoded, settings: s, analysis: analysis, masks: masks)
        }
        let e = finished.extent
        return (finished, region.denormalized(in: e).integral.intersection(e))
    }

    /// The decode for `s` at `scale`, right (in memory) around the part `region` shows, and
    /// stretched from its edges beyond it.
    private func decode(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double,
                        region: CGRect, note: (String) -> Void) throws -> CIImage {
        if let held, held.scale == scale, held.settings.sameDecode(as: s),
           held.rect.contains(Self.needed(region, settings: s, extent: held.extent)) {
            return held.image
        }
        // On the iPhone, Core Image now and then gives back an all-black picture from the
        // full-resolution RAW (docs/render-spike.md, "Black frames"): never held. Decoded once
        // more; black again, this render fails (the preview shows instead).
        var made: (extent: CGRect, rect: CGRect, cg: CGImage)?
        for attempt in 0..<2 {
            let full = try EditRenderer.decode(source, settings: s, scale: scale)
            decodes += 1
            let extent = full.extent
            let rect = Self.needed(region, settings: s, extent: extent)
            guard !rect.isEmpty, let cg = EditRenderer.context.createCGImage(full, from: rect, format: .RGBAh,
                                                                             colorSpace: EditRenderer.linearSRGB)
            else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
            if !Self.isBlack(cg) {
                made = (extent, rect, cg)
                break
            }
            note(attempt == 0 ? "zoomed decode black: decoding again" : "zoomed decode black again: not shown")
        }
        guard let (extent, rect, cg) = made else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
        let image = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .clampedToExtent().cropped(to: extent)
        held = (s, scale, extent, rect, image, HeldMaps(rect: rect))
        return image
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

    /// Bytes the held decode and its masks take.
    var heldBytes: Int { held.map { Int($0.rect.width) * Int($0.rect.height) * 8 + $0.maps.bytes } ?? 0 }
    /// Masks made over the held decode (tests).
    var mapsMade: Int { held?.maps.made ?? 0 }

    /// Lets go of the held decode and its masks.
    func release() { held = nil }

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
