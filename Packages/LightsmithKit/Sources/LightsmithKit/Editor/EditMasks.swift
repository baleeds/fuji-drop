import CoreGraphics
import CoreImage
import Foundation

/// A part of the picture the Masks tool can adjust on its own, in render order: the scene
/// model's regions first, then the background and subject (Vision's foreground), then people
/// (Vision) on top.
public enum MaskRegion: String, CaseIterable, Sendable {
    case sky, mountains, greenery, flowers, water, buildings, walls, windows, ground, vehicles, animals
    case background, subject, person, skin
    /// People as a mask in Masks (docs/PORTRAIT-PLAN.md, version 32): the person mask with every
    /// mask's sliders, added only when wanted. `person` and `skin`, side by side, are Portrait's
    /// Person and Skin. Not in `allCases` (it measures nothing of its own: it's the person's).
    case people
    /// Made by hand, not found (docs/MASKS-PLAN.md M5): a selection's gradient (`MaskGradient`),
    /// brush (`MaskBrush`) or smart selection (`MaskSelected`). Not in `allCases`, which are the
    /// regions measured in a photo.
    case linearGradient = "linear", radialGradient = "radial", brush, selected

    /// The regions measured in a photo, in render order (not the gradients, which are drawn).
    public static let allCases: [MaskRegion] = [
        .sky, .mountains, .greenery, .flowers, .water, .buildings, .walls, .windows, .ground, .vehicles, .animals,
        .background, .subject, .person, .skin,
    ]

    /// The regions a layer can be of that are found in a photo, not drawn: the measured ones,
    /// then People (the mask, on the person's). An edit's plain region layers are of these.
    public static let found: [MaskRegion] = allCases + [.people]

    /// What's drawn by hand, as the Masks tool offers them: the gradients and the brush.
    public static let drawn: [MaskRegion] = [.linearGradient, .radialGradient, .brush]

    /// Whether it's a gradient.
    public var isGradient: Bool { self == .linearGradient || self == .radialGradient }

    /// Whether it's made by hand (a gradient, a brush, a smart selection), not found in the photo.
    public var isDrawn: Bool { isGradient || self == .brush || self == .selected }

    /// Whether it was found, from what was measured: people, a subject, and which scene groups
    /// (`SceneMask.has`). One rule for measured masks (`EditMasks.has`) and a saved record
    /// (`PhotoMeasurements.regions`).
    func found(people: Bool, subject: Bool, scene: (SceneGroup) -> Bool) -> Bool {
        if let group = sceneGroup { return scene(group) }
        switch self {
        // Made by hand, not found.
        case .linearGradient, .radialGradient, .brush, .selected: return false
        case .subject, .background: return subject
        default: return people
        }
    }

    /// The region whose measured mask it is: People's is the person's (coverage, tones, the
    /// stored mask, its Highlights shoulder, its mask group); every other its own. (Exhaustive
    /// switches, its colour and icon, name it beside the person.)
    var measured: MaskRegion { self == .people ? .person : self }

    /// The scene model's group; nil for the rest (Vision).
    public var sceneGroup: SceneGroup? {
        switch self {
        case .sky: return .sky
        case .mountains: return .mountain
        case .greenery: return .vegetation
        case .flowers: return .flower
        case .water: return .water
        case .buildings: return .building
        case .walls: return .wall
        case .windows: return .window
        case .ground: return .ground
        case .vehicles: return .vehicle
        case .animals: return .animal
        case .background, .subject, .person, .skin, .people, .linearGradient, .radialGradient, .brush, .selected: return nil
        }
    }

    /// The sliders that suit the region, in the order the editor shows them. Dehaze where haze
    /// sits (sky, distant mountains, water, buildings, the view through windows, the
    /// background); Clarity where there's structure to bring out (clouds, mountains, buildings,
    /// ground, vehicles, animals' fur, the subject) or to soften (the background); Texture and
    /// Sharpening (`EditDetail.swift`) on every scene region and the subject and background, to
    /// crisp (foliage, fabric, stone) or soften (sky, walls); Temperature and Tint, the region's own
    /// white balance, on every one (they took Warmth's and Hue's place in version 32). Windows' Exposure and Highlights, on the
    /// light before the stock, bring back a bright view outside; Skin's Highlights, glare and sun
    /// on the skin, and its Uniformity, its colour evened out; a drawn mask's (gradients, the brush, smart selections), the bright end of what it's
    /// over. Portrait's Person has its light only and its Skin Highlights, Uniformity and colour
    /// only. Lens Blur (`LensBlur`, added to the Detail tool's) on
    /// every region but Skin (People has it, on the person): it only ever smooths what's already
    /// out of focus, so on the Subject it reaches only its soft parts.

    public var sliders: [MaskSlider] {
        let own = ownSliders
        return self == .skin ? own : own + [.lensBlur]
    }

    private var ownSliders: [MaskSlider] {
        switch self {
        // Portrait's Person (Highlights and Shadows since version 32); its Lens Blur only kept, for
        // older edits that set it on People.
        case .person: return [.exposure, .contrast, .highlights, .shadows]
        case .skin: return [.highlights, .uniformity, .temperature, .tint, .saturation]
        // Every other the same set (docs/PORTRAIT-PLAN.md, "one slider set for every mask").
        default: return Self.sharedSliders
        }
    }

    /// The slider set of every scene and drawn mask, in the order the editors show it (Lens Blur
    /// added after, `sliders`).
    static let sharedSliders: [MaskSlider] = [.exposure, .contrast, .highlights, .shadows, .dehaze,
                                              .temperature, .tint, .saturation, .texture, .clarity, .sharpening]

    /// What sits several stops over the rest (the view through a window, a bright sky): its
    /// Exposure goes deeper (`exposureRange`), and its tone blends in stops
    /// (`EditSettings.blendsInStops`), so darkened that far it has no bright rim where its mask fades.
    public var deepExposure: Bool { self == .windows || self == .sky }

    /// The Exposure slider's range, stops.
    public var exposureRange: ClosedRange<Double> { deepExposure ? -4...2 : -2...2 }

    /// Where its Highlights shoulder starts and how hard it bends (`FilmTuning`). Every region has
    /// one since version 32 (docs/PORTRAIT-PLAN.md, one slider set for every mask): those without
    /// their own take the drawn masks', which can be over anything.
    var highlightsTuning: FilmTuning.Shoulder {
        switch measured {
        case .skin: return FilmTuning.skinHighlights
        case .windows: return FilmTuning.windowHighlights
        case .background: return FilmTuning.backgroundHighlights
        case .person: return FilmTuning.personHighlights
        default: return FilmTuning.drawnHighlights
        }
    }

    /// Whether it had a Highlights shoulder before version 32, when every region got one: used on
    /// one that hadn't, Highlights saves the edit as 32 (`EditSettings.usesPortraitFormat`).
    var hadHighlightsBefore32: Bool {
        switch self {
        case .skin, .windows, .background, .linearGradient, .radialGradient, .brush, .selected: return true
        default: return false
        }
    }

    /// Whether it has colour tools of its own (`MaskAdjustments.colorGrading`, `colorStudio`): every
    /// region but Portrait's Person, whose colour is its Skin's.
    public var hasColorTools: Bool { self != .person }

    /// The editors' sections of its sliders, in order: its light (Exposure, Contrast, Highlights,
    /// Shadows, Dehaze), its colour (Temperature, Tint, Saturation), its detail (Texture, Clarity,
    /// Sharpening, Lens Blur). Skin's are one Skin section (Highlights, then its colour), so the
    /// People mask doesn't show two Light sections in a row; the person's Lens Blur is a Lens
    /// section of its own, which the editors show under People's Face.
    public var sliderSections: [(title: String, sliders: [MaskSlider])] {
        if self == .skin { return [("Skin", sliders)] }
        let light: [MaskSlider] = [.exposure, .contrast, .highlights, .shadows, .dehaze]
        let colour: [MaskSlider] = [.temperature, .tint, .saturation]
        let detail: [MaskSlider] = self == .person ? [.texture, .clarity, .sharpening] : [.texture, .clarity, .sharpening, .lensBlur]
        let sections = [("Light", light.filter(sliders.contains)), ("Color", colour.filter(sliders.contains)),
                        ("Detail", detail.filter(sliders.contains)), (Self.lensSection, self == .person ? [.lensBlur] : [])]
        return sections.filter { !$0.1.isEmpty }
    }

    /// The section the editors show last, under People's Face: the person's Lens Blur.
    public static let lensSection = "Lens"

    static let sceneGroups = allCases.compactMap(\.sceneGroup)
}

/// One slider of a mask region (`MaskRegion.sliders`), and when it acts: Lens Blur on the decoded
/// light first of all (every layer's together, `LensBlur`); Exposure, Highlights, Shadows,
/// Contrast, Dehaze, Temperature and Tint on the light before the stock; the rest on the stock's
/// picture.
public enum MaskSlider: String, CaseIterable, Sendable {
    case exposure, highlights, shadows, contrast, dehaze, clarity, texture, sharpening, saturation, temperature, tint
    case lensBlur, uniformity

    /// Its slider's name in the editors.
    public var title: String { self == .lensBlur ? "Lens Blur" : rawValue.capitalized }

    /// Its slider's bar (both editors): colour for the colour sliders, grey for the rest.
    public var track: SliderTrack {
        switch self {
        case .temperature: return .temperature
        case .tint: return .tint
        case .saturation: return .saturation
        case .dehaze: return .reversed
        default: return .plain
        }
    }

    public var keyPath: WritableKeyPath<EditSettings.MaskAdjustments, Double> {
        switch self {
        case .exposure: return \.exposure
        case .highlights: return \.highlights
        case .shadows: return \.shadows
        case .contrast: return \.contrast
        case .dehaze: return \.dehaze
        case .clarity: return \.clarity
        case .texture: return \.texture
        case .sharpening: return \.sharpening
        case .saturation: return \.saturation
        case .temperature: return \.temperature
        case .tint: return \.tint
        case .lensBlur: return \.lensBlur
        case .uniformity: return \.uniformity
        }
    }
}

/// The Masks tool's measurements for one photo: Vision's people and skin and its foreground
/// subject, and the scene model's regions (sky, mountains, greenery, …). All are
/// measured from one decode at fixed settings (`PhotoReading`: the base exposure match, as-shot
/// white balance, the tuned noise reduction) at `EditAnalysis.decodeLongEdge`, so they don't move while exposure or white balance are
/// dragged, and the saved photo matches the preview.
public struct EditMasks: @unchecked Sendable {
    /// Nil when there are no people (or Vision failed).
    public let people: PeopleMask?
    /// Nil when not asked for or when the scene model failed (`sceneError` says why).
    public let scene: SceneMask?
    public let sceneError: String?
    /// Nil when not asked for, or when Vision finds no subject.
    public var subject: SubjectMask? = nil
    /// Each face's parts (eyes, lips, teeth, hair…). Nil when there are no faces or the face
    /// models failed.
    public var faces: FaceParts? = nil
    /// The people split between `faces`' faces (`PeopleSplit`), for Portrait's per-person
    /// adjustments. Nil without people and faces, or for masks saved before it was measured
    /// (`PhotoReading.measuringSplit`).
    public var split: PeopleSplit? = nil
    /// `split` when it's usable: people found, and a share for every face. What Portrait's
    /// per-person values render in (`PortraitPasses`), and what Claude adjusts and measures one
    /// person by; nil: everyone is All's.
    public var peopleSplit: PeopleSplit? {
        guard people != nil, let split, split.shares.count == faces?.faces.count else { return nil }
        return split
    }
    /// The light the photo was taken in and its content (`PhotoReading.classes`): the scene
    /// regions' conditions (`SkyRange`). Empty when the scene wasn't asked for or the models
    /// failed.
    public var classes: [AutoAdjust.SceneClass: Double] = [:]
    /// The photo's as-shot white balance, which the masks were measured at: where a region's own
    /// white balance is measured from when the edit has none (`EditRenderer.lightBalance`).
    /// Daylight for masks made without a photo (tests, measurements saved before it was kept).
    public var asShot = WhiteBalance(kelvin: 5500, tint: 0)
    public typealias WhiteBalance = (kelvin: Double, tint: Double)
    /// The found scene groups' masks baked over the reference decode (`baking`), at its size,
    /// 8-bit. Empty for masks saved before M4: those are fitted at each render, as before.
    public var baked: [SceneGroup: CIImage] = [:]
    /// The bright areas (Sky, Windows) matted by Edge blend over the reference decode at half the
    /// long edge (`baking`; docs/MASKS-PLAN.md M4b), at that size, 8-bit. A layer on one renders
    /// from it when it's there, else from its baked mask.
    public var matted: [SceneGroup: CIImage] = [:]
    /// The Subject matted by learned matting (`SubjectMatting`) over the reference decode at half
    /// the long edge (`baking`; docs/MASKS-PLAN.md M4b2), at that size, 8-bit. The Subject and
    /// Background render from it when it's there, else from the Subject's mask.
    public var mattedSubject: CIImage? = nil
    /// The people where they're the Subject as its matte, elsewhere as their mask (`baking`;
    /// M4b2), at the matted size, 8-bit. The Person layer, and the people taken out of the scene,
    /// render from it when it's there.
    public var mattedPerson: CIImage? = nil
    /// The photo's depth (`DepthEstimation`), made in the bake from the reference decode: 0…1,
    /// farthest to nearest, at the depth model's size in the picture's orientation, 8-bit. What
    /// Lens Blur blurs by (`LensBlur.defocus`). Nil until baked, or if the model failed.
    public var depth: CIImage? = nil
    /// How long each step took, for the editor's log ("decoded 0.21 s, people 0.40 s, …").
    public var timings = ""

    /// Measures people (the scene when `scene` is set, face parts when `faces` is, the subject
    /// when `subject` is) from the photo's reference decode (`ReferenceDecode`), whatever the
    /// edit; Vision, the face models and the scene model run side by side. `removals` (an
    /// edit's) are put in that decode first, so a removed person isn't found (docs/REMOVE-PLAN.md,
    /// "Masks after a removal"); their fills must be in `RemovalPatches` and their holes in `DrawnMasks`.
    public static func measure(_ source: EditRenderer.Source, scene wantsScene: Bool = true,
                               faces wantsFaces: Bool = true, subject wantsSubject: Bool = true,
                               removals: [Removal] = []) throws -> EditMasks {
        let reading = PhotoReading(reference: source, removals: removals)
        let cg = try reading.picture
        reading.prime([.people] + (wantsFaces ? [.faces] : []) + (wantsSubject ? [.subject] : []) + (wantsScene ? [.scene, .classes] : []))
        return reading.assembleMasks(picture: cg, scene: wantsScene, faces: wantsFaces, subject: wantsSubject)
    }

    /// Nothing measured: what a render uses for an edit whose masks are only drawn (gradients),
    /// or before the photo's masks have come.
    public static let unmeasured = EditMasks(people: nil, scene: nil, sceneError: nil)

    /// Whether faces were found.
    public var hasFaces: Bool { !(faces?.faces.isEmpty ?? true) }
    /// Whether People has anything to adjust: people or faces.
    public var hasPeople: Bool { people != nil || hasFaces }
    /// Whether the person mask was found (not only faces): what Portrait's Person and Skin need.
    public var hasPersonMask: Bool { people != nil }

    /// The regions found (`has`).
    public var regions: Set<MaskRegion> { Set(MaskRegion.allCases.filter(has)) }

    /// Whether the region was found in this photo.
    public func has(_ region: MaskRegion) -> Bool {
        region.found(people: people != nil, subject: subject != nil) { scene?.has($0) ?? false }
    }

    /// Share of the picture the region covers, if measured.
    public func coverage(_ region: MaskRegion) -> Double? {
        switch region.measured {
        case .person: return people?.personCoverage
        case .skin: return people?.skinCoverage
        case .subject: return subject?.coverage
        case .background: return subject.map { 1 - $0.coverage }
        default: return region.sceneGroup.flatMap { scene?.coverage[$0] }
        }
    }

    /// The region's tones, for its Contrast slider.
    func tones(_ region: MaskRegion) -> RegionTones {
        switch region.measured {
        case .person, .skin: return people?.personTones ?? .empty
        case .subject: return subject?.subjectTones ?? .empty
        case .background: return subject?.backgroundTones ?? .empty
        default: return region.sceneGroup.flatMap { scene?.tones[$0] } ?? .empty
        }
    }

    /// A layer's tones: its first selection's region's (the Background's for the Subject
    /// inverted). An inverted mask, or one of several selections, has none measured: the default.
    func tones(_ layer: Mask) -> RegionTones {
        layer.invertsMask || layer.isCombined ? .empty : tones(layer.region)
    }

    /// Share of the picture a layer covers, if measured.
    /// Nil for a mask of several selections: what they cover together isn't measured.
    public func coverage(_ layer: Mask) -> Double? {
        guard !layer.isCombined else { return nil }
        guard layer.invertsMask else { return coverage(layer.region) }
        return coverage(layer.kind).map { 1 - $0 }
    }

    /// The region's median sRGB-encoded luminance: its Contrast pivot.
    func midtone(_ region: MaskRegion) -> Double { tones(region).midtone }
}

extension MaskSlider {
    /// The slider's range on a layer of `region`.
    public func range(in region: MaskRegion) -> ClosedRange<Double> {
        switch self {
        case .exposure: return region.exposureRange
        default: return SliderRange.standard
        }
    }
}
