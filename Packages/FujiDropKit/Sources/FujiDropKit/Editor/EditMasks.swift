import CoreGraphics
import CoreImage
import Foundation

/// A part of the picture the Masks tool can adjust on its own, in render order: the scene
/// model's regions first, then people (Vision) on top.
public enum MaskRegion: String, CaseIterable, Sendable {
    case sky, greenery, water, person, skin

    /// The scene model's group; nil for people and skin (Vision).
    public var sceneGroup: SceneGroup? {
        switch self {
        case .sky: return .sky
        case .greenery: return .vegetation
        case .water: return .water
        case .person, .skin: return nil
        }
    }

    /// Exposure and contrast apply (all but skin).
    public var hasTone: Bool { self != .skin }
    /// Warmth, saturation and hue apply (all but person).
    public var hasColour: Bool { self != .person }

    static let sceneGroups = allCases.compactMap(\.sceneGroup)
}

/// The Masks tool's measurements for one photo: Vision's people and skin, and the scene model's
/// sky, greenery and water. Both are measured from one decode at fixed settings (the base
/// exposure match, as-shot white balance) at `EditAnalysis.decodeLongEdge`, so they don't move
/// while exposure or white balance are dragged, and the saved photo matches the preview.
public struct EditMasks: @unchecked Sendable {
    /// Nil when there are no people (or Vision failed).
    public let people: PeopleMask?
    /// Nil when not asked for or when the scene model failed (`sceneError` says why).
    public let scene: SceneMask?
    public let sceneError: String?
    let baseExposure: Double
    /// Each face's parts (eyes, lips, teeth, hair…). Nil when there are no faces or the face
    /// models failed.
    public var faces: FaceParts? = nil

    /// Measures people (the scene when `scene` is set, face parts when `faces` is) from one
    /// decode; Vision, the face models and the scene model run side by side.
    public static func measure(_ source: EditRenderer.Source, baseExposure: Double, scene wantsScene: Bool = true,
                               faces wantsFaces: Bool = true) throws -> EditMasks {
        var fixed = EditSettings()
        fixed.baseExposure = baseExposure
        let decoded = try EditRenderer.decode(source, settings: fixed, scale: source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
        guard let cg = EditRenderer.context.createCGImage(decoded, from: decoded.extent, format: .RGBA8, colorSpace: SRGB.space)
        else { throw EditRenderer.RenderError.cannotDecode(source.url.lastPathComponent) }
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: wantsScene ? 3 : 2) { i in
            if i == 0 {
                results.people = try? PeopleMask.measure(cg)
            } else if i == 1 {
                if wantsFaces { results.faces = try? FaceParts.measure(cg) }
            } else {
                do { results.scene = try SceneMask.measure(cg) } catch { results.sceneError = error.localizedDescription }
            }
        }
        // Skin exact on faces; the face parts' skin widened to heads and necks.
        var people = results.people, faces = results.faces
        if let p = people, let f = faces {
            let refined = p.refiningSkin(with: f, picture: cg)
            people = refined.people
            if let head = refined.headSkin { faces = f.with(skin: head) }
        }
        return EditMasks(people: people, scene: results.scene, sceneError: results.sceneError,
                         baseExposure: baseExposure, faces: faces)
    }

    /// Each worker writes its own field.
    private final class Results: @unchecked Sendable {
        var people: PeopleMask?
        var faces: FaceParts?
        var scene: SceneMask?
        var sceneError: String?
    }

    /// Whether the region was found in this photo.
    public func has(_ region: MaskRegion) -> Bool {
        if let group = region.sceneGroup { return scene?.has(group) ?? false }
        return people != nil
    }

    /// Share of the picture the region covers, if measured.
    public func coverage(_ region: MaskRegion) -> Double? {
        switch region {
        case .person: return people?.personCoverage
        case .skin: return people?.skinCoverage
        default: return region.sceneGroup.flatMap { scene?.coverage[$0] }
        }
    }

    /// The region's tones, for its Contrast slider.
    func tones(_ region: MaskRegion) -> RegionTones {
        switch region {
        case .person, .skin: return people?.personTones ?? .empty
        default: return region.sceneGroup.flatMap { scene?.tones[$0] } ?? .empty
        }
    }

    /// The region's median sRGB-encoded luminance: its Contrast pivot.
    func midtone(_ region: MaskRegion) -> Double { tones(region).midtone }
}
