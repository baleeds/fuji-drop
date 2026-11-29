import CoreImage
import CoreImage.CIFilterBuiltins
import FujiDropKit
import UIKit

/// Spike: runs the scene model on a preview and tints one mask group, to judge mask quality
/// and speed on the phone. Not an editing feature yet.
enum SceneMaskOverlay {
    enum Edges: String, CaseIterable, Identifiable {
        case refined = "Refined edges", bilinear = "Raw (bilinear)"
        var id: String { rawValue }
    }

    struct Result {
        let image: UIImage
        let caption: String
        let log: String
    }

    /// Loaded once; the first load compiles the model (a second or two).
    private static let shared = Loader()

    private final class Loader: @unchecked Sendable {
        private let lock = NSLock()
        private var segmenter: SceneSegmenter?
        func get() async throws -> SceneSegmenter {
            if let s = lock.withLock({ segmenter }) { return s }
            let s = try await SceneSegmenter.load()
            lock.withLock { segmenter = s }
            return s
        }
    }

    private static let context = CIContext()
    /// Segmentation results per preview, so switching groups doesn't rerun the model.
    nonisolated(unsafe) private static var cache: [URL: SceneMasks] = [:]
    private static let cacheLock = NSLock()

    static func render(previewURL: URL, group: SceneGroup, edges: Edges) async -> Result? {
        guard let segmenter = try? await shared.get() else { return nil }
        let loadNote = String(format: "model load %.2f s", segmenter.loadSeconds)
        return await Background.vision {
            guard let photo = ImageLoading.thumbnail(at: previewURL, maxPixelSize: 1920) else { return nil }
            let cached = cacheLock.withLock { cache[previewURL] }
            let masks: SceneMasks
            if let cached {
                masks = cached
            } else {
                guard let fresh = try? segmenter.segment(photo) else { return nil }
                cacheLock.withLock { cache[previewURL] = fresh }
                masks = fresh
            }

            let t0 = Date()
            let guide = CIImage(cgImage: photo)
            let mask = edges == .refined
                ? masks.refinedMask(group, guide: guide)
                : masks.bilinearMask(group, fitting: guide)
            guard let mask else { return nil }
            let tint = CIImage(color: CIColor(red: 1, green: 0, blue: 1)).cropped(to: guide.extent)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = tint
            blend.backgroundImage = guide
            blend.maskImage = mask.applyingFilter("CIColorMatrix", parameters: [
                // 65% tint where the mask is full.
                "inputRVector": CIVector(x: 0.65, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0.65, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.65, w: 0),
            ])
            guard let output = blend.outputImage,
                  let cg = context.createCGImage(output, from: guide.extent) else { return nil }
            let refineSeconds = Date().timeIntervalSince(t0)

            let coverage = masks.coverage[group] ?? 0
            let caption = String(format: "%@ %.0f%% · model %.0f ms · mask %.0f ms",
                                 group.rawValue.capitalized, coverage * 100,
                                 masks.inferenceSeconds * 1000, refineSeconds * 1000)
            let all = SceneGroup.allCases
                .map { String(format: "%@ %.0f%%", $0.rawValue, (masks.coverage[$0] ?? 0) * 100) }
                .joined(separator: ", ")
            let log = String(format: "Scene masks %@ (%d×%d grid, %@, model %.0f ms, %@ %.0f ms): %@",
                             previewURL.deletingPathExtension().lastPathComponent, masks.width, masks.height,
                             loadNote, masks.inferenceSeconds * 1000, edges.rawValue, refineSeconds * 1000, all)
            return Result(image: UIImage(cgImage: cg), caption: caption, log: log)
        }
    }
}
