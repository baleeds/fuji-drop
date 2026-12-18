import LightsmithKit
import SwiftUI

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

extension PortraitSection.Slider {
    /// The control it is (docs/PER-PERSON-PLAN.md): what a person's own value is kept under. Nil
    /// for People's Lens Blur from older edits, All's alone.
    var control: PortraitControl? {
        switch self {
        case let .layer(region, slider, _): return PortraitControl(region, slider)
        case let .face(_, path): return PortraitControl.allCases.first { $0.face == path }
        }
    }
}

extension PortraitSection.Slider {
    /// Its value for `person` (nil: All) in `settings`, and where a reset puts it: a person's
    /// default is All's value. People's Lens Blur from older edits (no control) is All's alone.
    func value(in settings: Binding<EditSettings>, person: FaceKey?) -> (value: Binding<Double>, default: Double) {
        guard let control else {
            switch self {
            case let .layer(region, slider, _): return (settings[region][dynamicMember: slider.keyPath], 0)
            case let .face(_, path): return (settings[dynamicMember: path], 0)
            }
        }
        return (settings.portrait(control, person: person), person == nil ? 0 : settings.wrappedValue.allValue(control))
    }
}

extension PortraitSection {
    /// The sliders it shows with `person` selected (nil: All, `sliders(in:)`): a person's are the
    /// ones they can have their own of.
    func sliders(in s: EditSettings, person: FaceKey?) -> [Slider] {
        person == nil ? sliders(in: s) : sliders.filter { $0.control != nil }
    }

    /// Whether `person` has their own value of `slider` (its title in the accent colour).
    static func isOverridden(_ slider: Slider, in s: EditSettings, person: FaceKey?) -> Bool {
        guard let person, let control = slider.control else { return false }
        return s.isOverridden(control, person: person)
    }

    /// Whether `person` has their own value of any of its sliders (its dot on their page).
    func isOverridden(_ s: EditSettings, person: FaceKey) -> Bool {
        sliders.contains { $0.control.map { s.isOverridden($0, person: person) } ?? false }
    }
}

extension Binding where Value == EditSettings {
    /// A Portrait slider's value for `person` (nil: All). A person's set back to All's (a reset
    /// goes to it) follows All again (`EditSettings.setValue`).
    func portrait(_ control: PortraitControl, person: FaceKey?) -> Binding<Double> {
        Binding<Double>(
            get: { wrappedValue.value(control, person: person) },
            set: { wrappedValue.setValue(control, $0, person: person) })
    }
}

extension EnvironmentValues {
    /// A slider's title in the accent colour: a Portrait person's own value, not All's.
    @Entry var sliderTitleAccent = false
}
