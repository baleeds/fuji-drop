import LightsmithKit

/// Portrait's sections (docs/PORTRAIT-PLAN.md), in order: the person's light and their skin (the
/// person and skin layers, `MaskRegion.person` and `.skin`), then Face Enhance on each face. The
/// Mac shows them all; the iPhone one at a time, as chips.
enum PortraitSection: String, CaseIterable, Identifiable {
    case person = "Person", skin = "Skin", face = "Face", eyes = "Eyes", mouth = "Mouth", hair = "Hair"
    var id: String { rawValue }

    /// One of a section's sliders: a layer's (`title` in place of its own name: Skin's
    /// Highlights is Shine), or a Face Enhance amount.
    enum Slider: Hashable {
        case layer(MaskRegion, MaskSlider, title: String? = nil)
        case face(String, WritableKeyPath<EditSettings, Double>)
    }

    var sliders: [Slider] {
        switch self {
        case .person: return [MaskSlider.exposure, .contrast, .highlights, .shadows].map { .layer(.person, $0) }
        case .skin:
            return [.layer(.skin, .highlights, title: "Shine")]
                + [MaskSlider.uniformity, .temperature, .tint, .saturation].map { .layer(.skin, $0) }
        case .face: return [.face("Smooth Skin", \.faceSkin), .face("Blemishes", \.faceBlemishes)]
        case .eyes:
            return [.face("Brow Shadow", \.faceBrowShadow), .face("Under Eyes", \.faceUnderEyes),
                    .face("Eye Whites", \.faceEyeWhites), .face("Iris", \.faceIris)]
        case .mouth: return [.face("Lips", \.faceLips), .face("Teeth", \.faceTeeth)]
        case .hair: return [.face("Definition", \.faceHairDefinition), .face("Color", \.faceHairColor)]
        }
    }

    /// The sliders it shows on the edit `s`: Person also People's Lens Blur from older edits while
    /// it's set, to take it out.
    func sliders(in s: EditSettings) -> [Slider] {
        self == .person && s[.person].usesLensBlur ? sliders + [.layer(.person, .lensBlur)] : sliders
    }

    /// Its sliders are the person's or their skin's (they need a person found), not a face's.
    var isPeople: Bool { self == .person || self == .skin }

    /// Whether the edit moves any of its sliders (the iPhone tab's dot). Person and Skin: anything
    /// on their layers (People's Lens Blur from older edits too).
    func isAdjusted(_ s: EditSettings) -> Bool {
        switch self {
        case .person: return !s[.person].isIdentity
        case .skin: return !s[.skin].isIdentity
        default:
            return sliders.contains {
                if case .face(_, let path) = $0 { return s[keyPath: path] > 0.001 }
                return false
            }
        }
    }
}
