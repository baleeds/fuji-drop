import CoreGraphics
import CoreImage
import Foundation

/// A part of the picture the Masks tool can adjust on its own, in render order: the scene
/// model's regions first, then the background and subject (Vision's foreground), then people
/// (Vision) on top.
public enum MaskRegion: String, CaseIterable, Sendable {
    case sky, mountains, greenery, flowers, water, buildings, walls, windows, ground, vehicles, animals
    case background, subject, person, skin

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
        case .background, .subject, .person, .skin: return nil
        }
    }

    /// The sliders that suit the region, in the order the editor shows them. Dehaze where haze
    /// sits (sky, distant mountains, water, buildings, the view through windows, the
    /// background); Clarity where there's structure to bring out (mountains, buildings, ground,
    /// vehicles, animals' fur, the subject) or to soften (the background); Texture and
    /// Sharpening (`EditDetail.swift`) on every scene region and the subject and background, to
    /// crisp (foliage, fabric, stone) or soften (sky, walls); Hue where a colour is the point
    /// (sky, foliage, flowers, water, paintwork, skin). Windows' Exposure, on the light before
    /// the stock, brings back a bright view outside. People have tone only and skin colour only:
    /// their keys are the People tool's, kept for saved edits.
    public var sliders: [MaskSlider] {
        switch self {
        case .sky: return [.exposure, .contrast, .dehaze, .texture, .sharpening, .warmth, .saturation, .hue]
        case .mountains: return [.exposure, .contrast, .dehaze, .clarity, .texture, .sharpening, .warmth, .saturation]
        case .greenery: return [.exposure, .contrast, .clarity, .texture, .sharpening, .warmth, .saturation, .hue]
        case .flowers: return [.exposure, .contrast, .texture, .sharpening, .warmth, .saturation, .hue]
        case .water: return [.exposure, .contrast, .dehaze, .texture, .sharpening, .warmth, .saturation, .hue]
        case .buildings: return [.exposure, .contrast, .dehaze, .clarity, .texture, .sharpening, .warmth, .saturation]
        case .walls: return [.exposure, .contrast, .texture, .sharpening, .warmth, .saturation]
        case .windows: return [.exposure, .contrast, .dehaze, .warmth, .saturation]
        case .ground: return [.exposure, .contrast, .clarity, .texture, .sharpening, .warmth, .saturation]
        case .vehicles: return [.exposure, .contrast, .clarity, .texture, .sharpening, .warmth, .saturation, .hue]
        case .animals: return [.exposure, .contrast, .clarity, .texture, .sharpening, .warmth, .saturation]
        case .background: return [.exposure, .contrast, .dehaze, .clarity, .texture, .sharpening, .warmth, .saturation]
        case .subject: return [.exposure, .contrast, .clarity, .texture, .sharpening, .warmth, .saturation]
        case .person: return [.exposure, .contrast]
        case .skin: return [.warmth, .saturation, .hue]
        }
    }

    static let sceneGroups = allCases.compactMap(\.sceneGroup)
}

/// One slider of a mask region (`MaskRegion.sliders`), and when it acts: Exposure, Contrast
/// and Dehaze on the light before the stock, the rest on the stock's picture.
public enum MaskSlider: String, CaseIterable, Sendable {
    case exposure, contrast, dehaze, clarity, texture, sharpening, warmth, saturation, hue

    public var keyPath: WritableKeyPath<EditSettings.MaskAdjustments, Double> {
        switch self {
        case .exposure: return \.exposure
        case .contrast: return \.contrast
        case .dehaze: return \.dehaze
        case .clarity: return \.clarity
        case .texture: return \.texture
        case .sharpening: return \.sharpening
        case .warmth: return \.warmth
        case .saturation: return \.saturation
        case .hue: return \.hue
        }
    }
}

/// The Masks tool's measurements for one photo: Vision's people and skin and its foreground
/// subject, and the scene model's regions (sky, mountains, greenery, …). All are
/// measured from one decode at fixed settings (the base exposure match, as-shot white balance)
/// at `EditAnalysis.decodeLongEdge`, so they don't move while exposure or white balance are
/// dragged, and the saved photo matches the preview.
public struct EditMasks: @unchecked Sendable {
    /// Nil when there are no people (or Vision failed).
    public let people: PeopleMask?
    /// Nil when not asked for or when the scene model failed (`sceneError` says why).
    public let scene: SceneMask?
    public let sceneError: String?
    /// Nil when not asked for, or when Vision finds no subject.
    public var subject: SubjectMask? = nil
    let baseExposure: Double
    /// The frame's ISO for its noise (`Source.noiseISO`: a merge's divided by its frames of
    /// light), for holding detail back on noisy frames (`DetailTuning`).
    public var iso: Double? = nil
    /// Each face's parts (eyes, lips, teeth, hair…). Nil when there are no faces or the face
    /// models failed.
    public var faces: FaceParts? = nil
    /// How long each step took, for the editor's log ("decode 0.21 s, people 0.40 s, …").
    public var timings = ""

    /// Measures people (the scene when `scene` is set, face parts when `faces` is, the subject
    /// when `subject` is) from one decode; Vision, the face models and the scene model run side
    /// by side.
    public static func measure(_ source: EditRenderer.Source, baseExposure: Double, scene wantsScene: Bool = true,
                               faces wantsFaces: Bool = true, subject wantsSubject: Bool = true) throws -> EditMasks {
        let start = Date()
        var fixed = EditSettings()
        fixed.baseExposure = baseExposure
        let decoded = try EditRenderer.decode(source, settings: fixed, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
        guard let cg = EditRenderer.context.createCGImage(decoded, from: decoded.extent, format: .RGBA8, colorSpace: SRGB.space)
        else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
        let decodeSeconds = Date().timeIntervalSince(start)
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            let t0 = Date()
            switch i {
            case 0: results.people = try? PeopleMask.measure(cg)
            case 1: if wantsFaces { results.faces = try? FaceParts.measure(cg) }
            case 2: if wantsSubject { results.subject = try? SubjectMask.measure(cg) }
            default:
                guard wantsScene else { return }
                // The model sees the RAW as a finished photo; tones come from the fixed decode.
                let input = SceneModelInput.make(source)
                results.sceneInputSeconds = Date().timeIntervalSince(t0)
                if input == nil {
                    // The linear decode reads dark and flat to the model: worse masks, so say so.
                    results.sceneInputFallback = true
                    StockLibrary.log.error("Scene model input didn't render; running on the fixed decode instead")
                }
                do { results.scene = try SceneMask.measure(input ?? cg, tones: cg) }
                catch { results.sceneError = error.localizedDescription }
            }
            let seconds = Date().timeIntervalSince(t0)
            switch i {
            case 0: results.peopleSeconds = seconds
            case 1: results.facesSeconds = seconds
            case 2: results.subjectSeconds = seconds
            default: results.sceneSeconds = seconds
            }
        }
        // Skin exact on faces; the face parts' skin widened to heads and necks.
        var people = results.people, faces = results.faces
        if let p = people, let f = faces {
            let refined = p.refiningSkin(with: f, picture: cg)
            people = refined.people
            if let head = refined.headSkin { faces = f.with(skin: head) }
        }
        var masks = EditMasks(people: people, scene: results.scene, sceneError: results.sceneError,
                              subject: results.subject, baseExposure: baseExposure, faces: faces)
        masks.iso = source.noiseISO
        let r = results
        masks.timings = String(format: "decode %.2f s, people %.2f s, faces %.2f s, subject %.2f s, scene %.2f s (input %.2f s, model %.2f s), total %.2f s",
                               decodeSeconds, r.peopleSeconds, r.facesSeconds, r.subjectSeconds, r.sceneSeconds, r.sceneInputSeconds,
                               results.scene?.inferenceSeconds ?? 0, Date().timeIntervalSince(start))
        if r.sceneInputFallback { masks.timings += " (scene input fell back to the fixed decode)" }
        return masks
    }

    /// Each worker writes its own field.
    private final class Results: @unchecked Sendable {
        var people: PeopleMask?
        var faces: FaceParts?
        var scene: SceneMask?
        var sceneError: String?
        var subject: SubjectMask?
        var sceneInputFallback = false
        var peopleSeconds = 0.0, facesSeconds = 0.0, subjectSeconds = 0.0, sceneSeconds = 0.0, sceneInputSeconds = 0.0
    }

    /// Whether the region was found in this photo.
    public func has(_ region: MaskRegion) -> Bool {
        if let group = region.sceneGroup { return scene?.has(group) ?? false }
        switch region {
        case .subject, .background: return subject != nil
        default: return people != nil
        }
    }

    /// Share of the picture the region covers, if measured.
    public func coverage(_ region: MaskRegion) -> Double? {
        switch region {
        case .person: return people?.personCoverage
        case .skin: return people?.skinCoverage
        case .subject: return subject?.coverage
        case .background: return subject.map { 1 - $0.coverage }
        default: return region.sceneGroup.flatMap { scene?.coverage[$0] }
        }
    }

    /// The region's tones, for its Contrast slider.
    func tones(_ region: MaskRegion) -> RegionTones {
        switch region {
        case .person, .skin: return people?.personTones ?? .empty
        case .subject: return subject?.subjectTones ?? .empty
        case .background: return subject?.backgroundTones ?? .empty
        default: return region.sceneGroup.flatMap { scene?.tones[$0] } ?? .empty
        }
    }

    /// The region's median sRGB-encoded luminance: its Contrast pivot.
    func midtone(_ region: MaskRegion) -> Double { tones(region).midtone }
}
