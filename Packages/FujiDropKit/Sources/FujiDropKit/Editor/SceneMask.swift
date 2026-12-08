import CoreGraphics
import CoreImage
import Foundation

/// Where the scene model's regions (sky, mountains, greenery, flowers, water, buildings, walls,
/// windows, ground, vehicles, animals) are, for the Masks tool.
///
/// From the bundled scene model (`SceneSegmenter`, EfficientViT-Seg B2 on ADE20K), run on
/// `EditMasks`' fixed decode. The model's maps are coarse (1/8 of its 768×512 input, so 96×64
/// for a 3:2 photo) and are laid over the picture along its edges, with the people taken out
/// (`EditRenderer.maskImage`).
public struct SceneMask: @unchecked Sendable {
    /// Soft maps (0…1, one-channel, row 0 at the top) at the model's grid size.
    public let maps: [SceneGroup: CIImage]
    /// Share of the picture each group covers.
    public let coverage: [SceneGroup: Double]
    /// Share of the picture the model is fairly sure is the group (cells over 0.5).
    public let confident: [SceneGroup: Double]
    /// Each group's tones, for its Contrast slider.
    public let tones: [SceneGroup: RegionTones]
    public let inferenceSeconds: Double

    /// Groups with less than this coverage count as absent: the model's small detections are
    /// mostly noise.
    public static let minimumCoverage = 0.01
    /// Nor does a group the model is nowhere fairly sure of: a vague guess spread over a dark
    /// stage backdrop (sky) or a portrait's bokeh (mountains, buildings). Small enough for a
    /// room's windows.
    public static let minimumConfident = 0.005

    /// Whether the group was found. Mountains only count with sky in the picture: real ones
    /// rarely fill a frame, and a blurred background is the model's likeliest mistake.
    public func has(_ group: SceneGroup) -> Bool { Self.found(group, coverage: coverage, confident: confident) }

    /// `has`, from the coverage and confident shares (a saved record's too).
    static func found(_ group: SceneGroup, coverage: [SceneGroup: Double], confident: [SceneGroup: Double]) -> Bool {
        if group == .mountain, !found(.sky, coverage: coverage, confident: confident) { return false }
        return (coverage[group] ?? 0) >= minimumCoverage && (confident[group] ?? 0) >= minimumConfident
    }

    /// Measures the Masks tool's groups (`MaskRegion.sceneGroups`): the model runs on `image`
    /// (`SceneModelInput`), each group's tones come from `picture` (the editor's fixed decode, the
    /// same framing), both RGBA8 sRGB. Throws if the model can't load.
    public static func measure(_ image: CGImage, tones picture: CGImage? = nil) throws -> SceneMask? {
        #if DEBUG
        SceneSegmenter.debugProbe(image)
        #endif
        // Background measuring waits for the editor's renders (`EnginePriority`).
        EnginePriority.yield()
        let result = try SceneSegmenter.shared().segment(image)
        let image = picture ?? image
        guard let bytes = EditRenderer.rgba8Bytes(image) else { return nil }
        let row = image.bytesPerRow, gw = result.width, gh = result.height
        let coverage = result.coverage
        var maps: [SceneGroup: CIImage] = [:], tones: [SceneGroup: RegionTones] = [:]
        var confident: [SceneGroup: Double] = [:]
        for group in MaskRegion.sceneGroups {
            guard let p = result.probabilities[group] else { continue }
            maps[group] = EditRenderer.lumaImage(p, width: gw, height: gh)
            // Tones from the picture's pixels at the grid cells mostly in the group.
            var lumas: [Float] = []
            for gy in 0..<gh {
                let y = min(image.height - 1, Int((Double(gy) + 0.5) * Double(image.height) / Double(gh)))
                for gx in 0..<gw where p[gy * gw + gx] > 0.5 {
                    let x = min(image.width - 1, Int((Double(gx) + 0.5) * Double(image.width) / Double(gw)))
                    let o = y * row + x * 4
                    lumas.append(Float(SRGB.luma(Double(bytes[o]) / 255, Double(bytes[o + 1]) / 255, Double(bytes[o + 2]) / 255)))
                }
            }
            tones[group] = RegionTones(lumas: lumas, weights: [])
            confident[group] = Double(lumas.count) / Double(max(p.count, 1))
        }
        return SceneMask(maps: maps, coverage: Dictionary(uniqueKeysWithValues: MaskRegion.sceneGroups.map { ($0, Double(coverage[$0] ?? 0)) }),
                         confident: confident, tones: tones, inferenceSeconds: result.inferenceSeconds)
    }
}
