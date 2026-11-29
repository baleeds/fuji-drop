import CoreGraphics
import CoreImage
import Foundation

/// Where the sky, greenery and water are, for the Masks tool.
///
/// From the bundled scene model (`SceneSegmenter`, SegFormer-B0 on ADE20K). Measured like
/// `PeopleMask`: from a decode at fixed settings (the base exposure match, as-shot white balance)
/// at `EditAnalysis.decodeLongEdge`, so it doesn't move while exposure or white balance are
/// dragged, and the saved photo gets the same masks as the preview. The model's maps are coarse
/// (1/4 of its 768×512 input, so 192×128 for a 3:2 photo) and are laid over the picture along its
/// edges (`EditRenderer.upsample`). People are taken out of each mask when rendering, using
/// Vision's much finer person mask.
public struct SceneMask: @unchecked Sendable {
    /// Soft maps (0…1, one-channel, row 0 at the top) at the model's grid size.
    public let maps: [SceneGroup: CIImage]
    /// Share of the picture each group covers.
    public let coverage: [SceneGroup: Double]
    /// Median sRGB-encoded luminance of each group (in the fixed decode): the pivot for its
    /// Contrast slider.
    public let midtone: [SceneGroup: Double]
    public let inferenceSeconds: Double
    let baseExposure: Double

    /// Groups with less than this coverage count as absent.
    public static let minimumCoverage = 0.005

    public func has(_ group: SceneGroup) -> Bool { (coverage[group] ?? 0) >= Self.minimumCoverage }

    /// Measures the masks of a RAW. Throws if the model can't load.
    public static func measure(_ source: EditRenderer.Source, baseExposure: Double) throws -> SceneMask? {
        var fixed = EditSettings()
        fixed.baseExposure = baseExposure
        let decoded = try EditRenderer.decode(source, settings: fixed, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
        guard let cg = EditRenderer.context.createCGImage(decoded, from: decoded.extent, format: .RGBA8, colorSpace: SRGB.space)
        else { return nil }
        return try measure(cg, baseExposure: baseExposure)
    }

    /// Measures the masks of an sRGB picture.
    public static func measure(_ image: CGImage, baseExposure: Double = 0) throws -> SceneMask? {
        let result = try SceneSegmenter.shared().segment(image)
        // Each group's mid-tone: picture pixels at the grid cells mostly in the group, read from
        // an RGBA8 sRGB copy (whatever layout `image` has).
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: SRGB.space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = data.assumingMemoryBound(to: UInt8.self), row = context.bytesPerRow
        let gw = result.width, gh = result.height
        var maps: [SceneGroup: CIImage] = [:], coverage: [SceneGroup: Double] = [:], midtone: [SceneGroup: Double] = [:]
        for (group, p) in result.probabilities {
            maps[group] = EditRenderer.lumaImage(p, width: gw, height: gh)
            coverage[group] = Double(p.reduce(0, +)) / Double(max(p.count, 1))
            var lumas: [Float] = []
            for gy in 0..<gh {
                let y = min(image.height - 1, Int((Double(gy) + 0.5) * Double(image.height) / Double(gh)))
                for gx in 0..<gw where p[gy * gw + gx] > 0.5 {
                    let x = min(image.width - 1, Int((Double(gx) + 0.5) * Double(image.width) / Double(gw)))
                    let o = y * row + x * 4
                    lumas.append(Float(SRGB.luma(Double(bytes[o]) / 255, Double(bytes[o + 1]) / 255, Double(bytes[o + 2]) / 255)))
                }
            }
            midtone[group] = lumas.isEmpty ? 0.45 : min(max(Double(percentile(lumas, 0.5)), 0.1), 0.9)
        }
        return SceneMask(maps: maps, coverage: coverage, midtone: midtone,
                         inferenceSeconds: result.inferenceSeconds, baseExposure: baseExposure)
    }
}
