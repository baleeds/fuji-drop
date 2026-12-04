import CoreImage
import Foundation

/// The editor's sharp zoomed-in render: part of the finished picture at up to full resolution.
/// Decoding the RAW is nearly all of its cost, so it holds the decode around the area on
/// screen: a change that doesn't touch the decode (a film stock, any slider but Exposure,
/// white balance and noise) only runs the finish again. Panning past what it holds decodes
/// again. Blocking; one caller at a time (the editor's RAW queue).
public final class ZoomedRender: @unchecked Sendable {
    /// The decode around the last area, in memory, placed in the whole decode's extent.
    private var held: (settings: EditSettings, scale: Double, extent: CGRect, rect: CGRect, image: CIImage)?

    /// Around the area, room for the finish's widest reach (halation's blur, about 2.7 % of the
    /// long edge at three sigma; Clarity and local tone, about 2 %), as a fraction of the long edge.
    static let margin = 0.05
    /// RAW decodes made (tests).
    private(set) var decodes = 0

    public init() {}

    /// `region` (normalized, top-left origin, in the finished picture) rendered at `scale`
    /// (of the full-resolution finished picture), with the pixel rect it covers in the
    /// returned image's extent. As `EditRenderer.render` otherwise.
    public func render(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double, region: CGRect,
                       analysis: EditAnalysis?, masks: EditMasks?) throws -> (image: CIImage, rect: CGRect) {
        let decoded = try decode(source, settings: s, scale: scale, region: region)
        let finished = try EditRenderer.render(source, decoded: decoded, settings: s, analysis: analysis, masks: masks)
        let e = finished.extent
        return (finished, region.denormalized(in: e).integral.intersection(e))
    }

    /// The decode for `s` at `scale`, right (in memory) around the part `region` shows, and
    /// stretched from its edges beyond it.
    private func decode(_ source: EditRenderer.Source, settings s: EditSettings, scale: Double,
                        region: CGRect) throws -> CIImage {
        if let held, held.scale == scale, held.settings.sameDecode(as: s),
           held.rect.contains(Self.needed(region, settings: s, extent: held.extent)) {
            return held.image
        }
        let full = try EditRenderer.decode(source, settings: s, scale: scale)
        decodes += 1
        let extent = full.extent
        let rect = Self.needed(region, settings: s, extent: extent)
        guard !rect.isEmpty, let cg = EditRenderer.context.createCGImage(full, from: rect, format: .RGBAh,
                                                                         colorSpace: EditRenderer.linearSRGB)
        else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
        let image = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .clampedToExtent().cropped(to: extent)
        held = (s, scale, extent, rect, image)
        return image
    }

    /// Bytes the held decode takes (half float).
    var heldBytes: Int { held.map { Int($0.rect.width) * Int($0.rect.height) * 8 } ?? 0 }

    /// Lets go of the held decode.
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
