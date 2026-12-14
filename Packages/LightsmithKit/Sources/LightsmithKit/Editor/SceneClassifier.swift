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
    /// Vision's labels that say the photo is outdoors. CLIP's sun only counts as far as Vision
    /// sees one of these: on the owner's labels, every sun false alarm (a bright café, graduates
    /// against pale stone, a pool) had none, and every photo in sun had one (Dec 1).
    static let outdoorLabels = ["outdoor", "sky", "blue_sky", "snow", "beach", "sunbathing"]
    /// Vision's labels that say the photo is inside or on a stage: where it sees one, the
    /// outdoor lights give way to indoor by its confidence (CLIP read stage light as golden).
    static let indoorLabels = ["interior_room", "interior_shop", "kitchen", "kitchen_room", "living_room", "dining_room",
                               "bedroom", "bathroom_room", "restaurant", "bar", "museum", "classroom", "auditorium",
                               "theater", "performance", "concert", "nightclub", "singer", "microphone"]
    /// The light classes that only happen outdoors.
    static let outdoorLights: [AutoAdjust.SceneClass] = [.sun, .shade, .overcast, .golden, .dusk]
    /// Vision's confidence counts from `contentFloor` (weight 0) up to 1 (weight 1): its low
    /// confidences are noise ("snow" at 0.1 on a grey sky).
    static let contentFloor = 0.3
    /// Classes under this weight are left out of `describe`.
    static let describeFloor = 0.05

    /// Kept loaded (`GatedModel`): let go on memory pressure, loaded again for the next Auto.
    private static let model = GatedModel("SceneLight")
    /// The model's classes, in its outputs' order (its metadata); nil if it can't load.
    private static let classes: [AutoAdjust.SceneClass]? = {
        guard let m = try? model.loaded(),
              let names = (m.modelDescription.metadata[.creatorDefinedKey] as? [String: String])?["classes"]?
                  .split(separator: ",").map(String.init) else { return nil }
        let classes = names.compactMap(AutoAdjust.SceneClass.init(rawValue:))
        return classes.count == names.count ? classes : nil
    }()

    /// Loads the model in the background, so the first Auto doesn't wait on it (after an install
    /// the first load compiles for the device: seconds).
    public static func warmUp() {
        DispatchQueue.global(qos: .utility).async { _ = classes }
    }

    /// The light and content weights for `picture` (the photo as opened, sRGB), side by side.
    /// Empty when neither model can run.
    public static func classify(_ picture: CGImage) -> [AutoAdjust.SceneClass: Double] {
        final class Found: @unchecked Sendable { var light: [AutoAdjust.SceneClass: Double] = [:], seen: [String: Double]? }
        let found = Found()
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            if i == 0 { found.light = light(picture) } else { found.seen = visionLabels(picture) }
        }
        return combine(light: found.light, seen: found.seen)
    }

    /// CLIP's light checked against what Vision sees (`outdoorLabels`, `indoorLabels`), and
    /// Vision's content classes.
    /// Without Vision (`seen` nil: it failed), CLIP's light as it is and no content.
    static func combine(light: [AutoAdjust.SceneClass: Double], seen: [String: Double]?) -> [AutoAdjust.SceneClass: Double] {
        guard let seen else { return light }
        var out = light
        if let sun = out[.sun] { out[.sun] = sun * evidence(outdoorLabels, in: seen) }
        let inside = evidence(indoorLabels, in: seen)
        if inside > 0, !light.isEmpty {
            var moved = 0.0
            for c in outdoorLights { if let w = out[c] { out[c] = w * (1 - inside); moved += w * inside } }
            out[.indoor, default: 0] += moved
        }
        return out.merging(contentLabels.compactMapValues { labels in
            let w = evidence(labels, in: seen)
            return w > 0 ? w : nil
        }) { $1 }
    }

    /// How surely Vision sees any of `labels`: its highest confidence among them, counted from
    /// `contentFloor` (0) to 1.
    static func evidence(_ labels: [String], in seen: [String: Double]) -> Double {
        max(0, ((labels.compactMap { seen[$0] }.max() ?? 0) - contentFloor) / (1 - contentFloor))
    }

    /// The classes over `describeFloor`, strongest first, and the rules they add up to: "sun
    /// 0.98, snow 0.85: exposure +0.00, …".
    public static func describe(_ classes: [AutoAdjust.SceneClass: Double]) -> String {
        let named = classes.filter { $0.value >= describeFloor }.sorted { $0.value > $1.value }
            .map { String(format: "%@ %.2f", $0.key.rawValue, $0.value) }.joined(separator: ", ")
        let o = AutoAdjust.Offsets.blended(classes)
        return o == AutoAdjust.Offsets() ? named + ": no rule applies" : named + String(
            format: ": exposure %+.2f, highlights %+.2f, shadows %+.2f, vibrance %+.2f, skin highlights' target %+.0f, warmth %+.0f mireds, skin held %.0f%%",
            o.exposure, o.highlights, o.shadows, o.vibrance, o.skinTop, o.warmth, 100 * o.skinHeld)
    }

    /// One probability per light class (they sum to 1), from the centre square, as the model was
    /// tested (`probe.py`).
    static func light(_ picture: CGImage) -> [AutoAdjust.SceneClass: Double] {
        guard let classes else { return [:] }
        let s = min(picture.width, picture.height)
        guard let square = picture.cropping(to: CGRect(x: (picture.width - s) / 2, y: (picture.height - s) / 2, width: s, height: s)),
              let p = try? model.predict({ try BundledModel.input(square, for: $0) })
                  .featureValue(for: "probabilities")?.multiArrayValue else { return [:] }
        let values = FaceModels.floats(p)
        guard values.count == classes.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: zip(classes, values.map(Double.init)))
    }

    /// Vision's labels for `picture` and their confidence; nil if Vision failed.
    static func visionLabels(_ picture: CGImage) -> [String: Double]? {
        let request = VNClassifyImageRequest()
        guard (try? VisionGate.perform([request], on: VNImageRequestHandler(cgImage: picture))) != nil else { return nil }
        return Dictionary((request.results ?? []).map { ($0.identifier, Double($0.confidence)) }) { a, _ in a }
    }
}
