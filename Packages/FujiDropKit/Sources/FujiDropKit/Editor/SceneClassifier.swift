import CoreGraphics
import CoreML
import Foundation
import Vision

/// What Auto's scene rules (A8, `docs/AUTO-PLAN.md`) are weighted by: the light a photo was
/// taken in, from a zero-shot CLIP image encoder with the light prompts baked in
/// (`tools/scene-light/convert.py`, the `SceneLight` model), and content flags from Vision's
/// classifier. Each class's weight is its confidence, 0…1.
public enum SceneClassifier {
    /// Vision's labels for each content class (`VNClassifyImageRequest` identifiers).
    static let contentLabels: [AutoAdjust.SceneClass: [String]] = [
        .snow: ["snow", "skiing", "snowboarding", "glacier", "winter_sport"],
        .beach: ["beach", "sand", "sand_dune"],
        .fog: ["haze"],
        .fire: ["fire", "fireplace", "candle"],
        .stage: ["concert", "performance", "nightclub"],
    ]
    /// Vision's confidence counts from `contentFloor` (weight 0) up to 1 (weight 1): its low
    /// confidences are noise ("snow" at 0.1 on a grey sky).
    static let contentFloor = 0.3
    /// Classes under this weight are left out of `describe`.
    static let describeFloor = 0.05

    private static let model: (MLModel, [AutoAdjust.SceneClass])? = {
        guard let m = try? BundledModel.load("SceneLight"),
              let names = (m.modelDescription.metadata[.creatorDefinedKey] as? [String: String])?["classes"]?
                  .split(separator: ",").map(String.init) else { return nil }
        let classes = names.compactMap(AutoAdjust.SceneClass.init(rawValue:))
        return classes.count == names.count ? (m, classes) : nil
    }()

    /// Loads the model in the background, so the first Auto doesn't wait on it (after an install
    /// the first load compiles for the device: seconds).
    public static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = model }
    }

    /// The light and content weights for `picture` (the photo as opened, sRGB), side by side.
    /// Empty when neither model can run.
    public static func classify(_ picture: CGImage) -> [AutoAdjust.SceneClass: Double] {
        final class Found: @unchecked Sendable { var light: [AutoAdjust.SceneClass: Double] = [:], content: [AutoAdjust.SceneClass: Double] = [:] }
        let found = Found()
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            if i == 0 { found.light = light(picture) } else { found.content = content(picture) }
        }
        return found.light.merging(found.content) { $1 }
    }

    /// The classes over `describeFloor`, strongest first, and the rules they add up to: "sun
    /// 0.98, snow 0.85: exposure +0.00, …".
    public static func describe(_ classes: [AutoAdjust.SceneClass: Double]) -> String {
        let named = classes.filter { $0.value >= describeFloor }.sorted { $0.value > $1.value }
            .map { String(format: "%@ %.2f", $0.key.rawValue, $0.value) }.joined(separator: ", ")
        let o = AutoAdjust.Offsets.blended(classes)
        return o == AutoAdjust.Offsets() ? named + ": no rule applies" : named + String(
            format: ": exposure %+.2f, highlights %+.2f, shadows %+.2f, vibrance %+.2f, skin cap %+.0f",
            o.exposure, o.highlights, o.shadows, o.vibrance, o.skinCap)
    }

    /// One probability per light class (they sum to 1), from the centre square, as the model was
    /// tested (`probe.py`).
    static func light(_ picture: CGImage) -> [AutoAdjust.SceneClass: Double] {
        guard let (m, classes) = model else { return [:] }
        let s = min(picture.width, picture.height)
        guard let square = picture.cropping(to: CGRect(x: (picture.width - s) / 2, y: (picture.height - s) / 2, width: s, height: s)),
              let input = try? BundledModel.input(square, for: m),
              let p = try? m.prediction(from: input).featureValue(for: "probabilities")?.multiArrayValue else { return [:] }
        let values = FaceModels.floats(p)
        guard values.count == classes.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: zip(classes, values.map(Double.init)))
    }

    /// Vision's labels for `picture` and their confidence.
    static func visionLabels(_ picture: CGImage) -> [String: Double] {
        let request = VNClassifyImageRequest()
        guard (try? VNImageRequestHandler(cgImage: picture).perform([request])) != nil else { return [:] }
        return Dictionary((request.results ?? []).map { ($0.identifier, Double($0.confidence)) }) { a, _ in a }
    }

    /// Content classes Vision sees, weighted by its confidence over `contentFloor`.
    static func content(_ picture: CGImage) -> [AutoAdjust.SceneClass: Double] {
        let seen = visionLabels(picture)
        return contentLabels.compactMapValues { labels in
            let w = ((labels.compactMap { seen[$0] }.max() ?? 0) - contentFloor) / (1 - contentFloor)
            return w > 0 ? w : nil
        }
    }
}
