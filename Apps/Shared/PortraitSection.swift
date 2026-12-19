import LightsmithKit
import SwiftUI

/// Portrait's sections (docs/PORTRAIT-PLAN.md), in order: the person's light and their skin (the
/// person and skin layers, `MaskRegion.person` and `.skin`), then Face Enhance on each face. The
/// Mac shows them all; the iPhone one at a time, as chips.
enum PortraitSection: String, CaseIterable, Identifiable {
    case person = "Person", skin = "Skin", face = "Face", eyes = "Eyes", mouth = "Mouth", hair = "Hair"
    var id: String { rawValue }

    /// One of a section's sliders: a layer's, or a Face Enhance amount (`title` in place of its
    /// own name: Skin's Highlights is Shine, Hair's Definition and Color under their heading).
    enum Slider: Hashable {
        case layer(MaskRegion, MaskSlider, title: String? = nil)
        case face(PortraitControl, title: String? = nil)
    }

    var sliders: [Slider] {
        switch self {
        case .person: return [MaskSlider.exposure, .contrast, .highlights, .shadows].map { .layer(.person, $0) }
        case .skin:
            return [.layer(.skin, .highlights, title: EditControls.portraitName(.skinHighlights))]
                + [MaskSlider.uniformity, .temperature, .tint, .saturation].map { .layer(.skin, $0) }
        case .face: return [.face(.faceSkin), .face(.faceBlemishes)]
        case .eyes: return [.face(.faceBrowShadow), .face(.faceUnderEyes), .face(.faceEyeWhites), .face(.faceIris)]
        case .mouth: return [.face(.faceLips), .face(.faceTeeth)]
        case .hair: return [.face(.faceHairDefinition, title: "Definition"), .face(.faceHairColor, title: "Color")]
        }
    }

    /// The sliders it shows on the edit `s`: Person also People's Lens Blur from older edits while
    /// it's set, to take it out.
    func sliders(in s: EditSettings) -> [Slider] {
        self == .person && s[.person].usesLensBlur ? sliders + [.layer(.person, .lensBlur)] : sliders
    }

    /// Its sliders are the person's or their skin's (they need a person found), not a face's.
    var isPeople: Bool { self == .person || self == .skin }

    /// What its dot means (`EditScope`): under All, Person's and Skin's whole layers (People's
    /// Lens Blur from older edits too) or All's Face Enhance values; a person, their own values
    /// of its sliders.
    func scope(person: FaceKey?) -> EditScope {
        if person == nil, isPeople { return .portraitLayer(self == .person ? .person : .skin) }
        return .portraitControls(sliders.compactMap(\.control), person: person)
    }
}

extension PortraitSection.Slider {
    /// A Face Enhance slider's title: its own in the section, or its whole name. Nil for a layer's.
    var faceTitle: String? {
        guard case let .face(control, title) = self else { return nil }
        return title ?? control.faceTitle ?? control.rawValue
    }

    /// The control it is (docs/PER-PERSON-PLAN.md): what a person's own value is kept under. Nil
    /// for People's Lens Blur from older edits, All's alone.
    var control: PortraitControl? {
        switch self {
        case let .layer(region, slider, _): return PortraitControl(region, slider)
        case let .face(control, _): return control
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
            case let .face(control, _): return (settings.portrait(control, person: nil), 0)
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

    /// What a person's slider's accent title means: their own value of it. Nil under All, and
    /// for People's Lens Blur from older edits.
    static func scope(_ slider: Slider, person: FaceKey?) -> EditScope? {
        guard let person, let control = slider.control else { return nil }
        return .portraitControls([control], person: person)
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
