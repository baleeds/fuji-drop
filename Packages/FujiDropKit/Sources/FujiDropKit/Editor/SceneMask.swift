import CoreGraphics
import CoreImage
import Foundation

/// Where the sky, greenery and water are, for the Masks tool.
///
/// From the bundled scene model (`SceneSegmenter`, SegFormer-B0 on ADE20K), run on `EditMasks`'
/// fixed decode. The model's maps are coarse (1/4 of its 768×512 input, so 192×128 for a 3:2
/// photo) and are laid over the picture along its edges, with the people taken out
/// (`EditRenderer.maskImage`).
public struct SceneMask: @unchecked Sendable {
    /// Soft maps (0…1, one-channel, row 0 at the top) at the model's grid size.
    public let maps: [SceneGroup: CIImage]
    /// Share of the picture each group covers.
    public let coverage: [SceneGroup: Double]
    /// Median sRGB-encoded luminance of each group: the pivot for its Contrast slider.
    public let midtone: [SceneGroup: Double]
    public let inferenceSeconds: Double

    /// Groups with less than this coverage count as absent.
    public static let minimumCoverage = 0.005

    public func has(_ group: SceneGroup) -> Bool { (coverage[group] ?? 0) >= Self.minimumCoverage }

    /// Measures the Masks tool's groups (sky, vegetation, water) in an RGBA8 sRGB picture.
    /// Throws if the model can't load.
    public static func measure(_ image: CGImage) throws -> SceneMask? {
        let result = try SceneSegmenter.shared().segment(image)
        guard let bytes = EditRenderer.rgba8Bytes(image) else { return nil }
        let row = image.bytesPerRow, gw = result.width, gh = result.height
        let coverage = result.coverage
        var maps: [SceneGroup: CIImage] = [:], midtones: [SceneGroup: Double] = [:]
        for group in MaskRegion.sceneGroups {
            guard let p = result.probabilities[group] else { continue }
            maps[group] = EditRenderer.lumaImage(p, width: gw, height: gh)
            // Mid-tone from the picture's pixels at the grid cells mostly in the group.
            var lumas: [Float] = []
            for gy in 0..<gh {
                let y = min(image.height - 1, Int((Double(gy) + 0.5) * Double(image.height) / Double(gh)))
                for gx in 0..<gw where p[gy * gw + gx] > 0.5 {
                    let x = min(image.width - 1, Int((Double(gx) + 0.5) * Double(image.width) / Double(gw)))
                    let o = y * row + x * 4
                    lumas.append(Float(SRGB.luma(Double(bytes[o]) / 255, Double(bytes[o + 1]) / 255, Double(bytes[o + 2]) / 255)))
                }
            }
            midtones[group] = FujiDropKit.midtone(lumas)
        }
        return SceneMask(maps: maps, coverage: Dictionary(uniqueKeysWithValues: MaskRegion.sceneGroups.map { ($0, Double(coverage[$0] ?? 0)) }),
                         midtone: midtones, inferenceSeconds: result.inferenceSeconds)
    }
}
