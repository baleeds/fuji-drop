import CoreImage
import Foundation
import Synchronization

/// Baked masks (docs/MASKS-PLAN.md M4): each mask in its final shape at the reference decode's
/// size (`ReferenceDecode`, 1500 px), 8 bits, made once. A render lays a baked mask over its
/// picture as it is when the picture is that size (the iPhone's preview), or upsamples it once
/// along the picture's edges (a larger preview, the zoomed view, export), so nothing that renders
/// fits a mask again, and every render and device uses the same pixels.
///
/// Person, skin, subject and the face parts are measured at that size: they are their own baked
/// masks. The scene model's coarse maps are baked here: colour-fitted to the reference decode
/// (`GuidedMask`), with the windows' own rule (`WindowMask`). The bright areas, Sky and Windows,
/// are matted too (M4b): their baked mask enlarged over the reference decode at half the long
/// edge and refined there by Edge blend, kept at that size (`matted`) and enlarged plainly by
/// renders. The Subject is matted by learned matting at that size too (`SubjectMatting`, M4b2,
/// `mattedSubject`). The people aren't taken out of them: the render does that (one baked mask
/// times another), so regenerating People leaves the scene's baked masks as they are.
extension EditMasks {
    /// What the bake makes (`PhotoMeasurements.bakeVersion`); a record baked by an earlier one is
    /// baked again from its saved grids.
    /// - 1: M4a. Every found scene group fitted to the reference decode, Sky with `SkyRange`.
    /// - 2: M4b1. The same, Sky without `SkyRange`; Sky and Windows matted too (`matted`).
    /// - 3: M4b2. The same, and the Subject matted (`mattedSubject`).
    /// - 4: M4b2. The same, and the people from the Subject's matte (`mattedPerson`).
    /// - 5: The same, and the photo's depth (`depth`, Lens Blur's).
    public static let bakeVersion = 5

    /// Every found scene group (`SceneMask.has`) baked over `decoded`, the reference decode
    /// (linear, as `PhotoReading.decoded` holds it), and the bright areas and the Subject matted
    /// over the reference decode at half the long edge (`ReferenceDecode.mattingDecode` of
    /// `source`, made only when one needs matting); what's already baked or matted is kept.
    /// `removals`: those `decoded` has in (masks measured after removals), put in the half-size one too.
    public func baking(reference decoded: CIImage, source: EditRenderer.Source, removals: [Removal] = []) -> EditMasks {
        baking(reference: decoded, half: { try? ReferenceDecode.mattingDecode(source, removals: removals) })
    }

    /// `baking(reference:source:)` with the half-size decode from `half` (nil: nothing matted),
    /// and the Subject matted by `matte` (its mask laid over the half-size picture, the picture;
    /// 8-bit, as masks are kept; nil if matting failed: it stays unmatted, and is tried again at the next bake).
    /// The depth is measured by `depth` over the reference decode's guide (nil if it failed: tried
    /// again at the next bake).
    func baking(reference decoded: CIImage, half: () -> CIImage?,
                matte: (CIImage, CIImage) -> CIImage? = { try? SubjectMatting().matte($0, over: $1) },
                depth measureDepth: (CIImage) -> CIImage? = { try? DepthEstimation.depth(of: $0) }) -> EditMasks {
        guard needsBaking else { return self }
        // Exact, and made here, not held: they're kept by the masks.
        return EditRenderer.$quality.withValue(.exact) { EditRenderer.$heldMaps.withValue(nil) {
            let guide = EditRenderer.maskGuide(decoded)
            let guided = scene?.maps.values.first.flatMap { GuidedMask(guide: guide, gridWidth: $0.extent.width) }
            var out = self
            if out.depth == nil { out.depth = measureDepth(guide) }
            for region in MaskRegion.allCases {
                guard let scene, let group = region.sceneGroup, scene.has(group), baked[group] == nil, let map = scene.maps[group] else { continue }
                // At the reference decode's very extent, so a render at that size lays it as it is.
                out.baked[group] = EditRenderer.eightBit(EditRenderer.fitScene(region, map: map, guided: guided, guide: guide)
                    .cropped(to: decoded.extent))
            }
            let toMatte = out.unmatted
            guard !toMatte.isEmpty || out.needsSubjectMatte || out.needsPersonMatte, let half = half() else { return out }
            let halfGuide = EditRenderer.maskGuide(half)
            for (group, settings) in toMatte {
                guard let base = out.baked[group] else { continue }
                out.matted[group] = EditRenderer.eightBit(EdgeBlend.refine(EditRenderer.upsample(base, guide: halfGuide), guide: halfGuide, settings)
                    .cropped(to: halfGuide.extent))
            }
            // Last, the rest made: matting takes the most memory (`SubjectMatting`). Laid along the
            // picture's edges first, as the bright areas are, and rendered once (each is read twice).
            func laid(_ mask: CIImage) -> CIImage? { EditRenderer.eightBit(EditRenderer.upsample(mask, guide: halfGuide).cropped(to: halfGuide.extent)) }
            guard out.needsSubjectMatte || out.needsPersonMatte else { return out }
            let laidSubject = subject.flatMap { laid($0.subject) }
            if out.needsSubjectMatte, let laidSubject {
                out.mattedSubject = matte(laidSubject, halfGuide)
            }
            if out.needsPersonMatte, let laidSubject, let subjectMatte = out.mattedSubject, let person = people.flatMap({ laid($0.person) }) {
                out.mattedPerson = EditRenderer.eightBit(Self.person(person, subject: laidSubject, matte: subjectMatte))
            }
            return out
        } }
    }

    /// Whether a found scene group has no baked mask (masks saved before M4), a bright area or
    /// the Subject no matted one, or the depth isn't measured.
    public var needsBaking: Bool { needsFitting || !unmatted.isEmpty || needsSubjectMatte || needsPersonMatte || depth == nil }

    /// Whether the Subject was found and isn't matted yet.
    var needsSubjectMatte: Bool { subject != nil && mattedSubject == nil }

    /// Whether there are people and a Subject, and the people aren't matted yet.
    var needsPersonMatte: Bool { people != nil && subject != nil && mattedPerson == nil }

    /// The people (`person`, laid at the matte's size) with the Subject's matte where they're the
    /// Subject: where the person and the Subject (`subject`, as laid) overlap, grown by the
    /// trimap's reach outside (`SubjectMatting.outside`) so hair the matte finds past the masks'
    /// edge is in. Elsewhere (people who aren't the Subject), the person as they are. The matte is
    /// kept within that reach of the person too, so what else the Subject holds (a dog, a toy)
    /// doesn't join the people.
    static func person(_ person: CIImage, subject: CIImage, matte: CIImage) -> CIImage {
        let e = person.extent, reach = SubjectMatting.outside * max(e.width, e.height)
        func over(_ m: CIImage) -> CIImage { m.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.5]) }
        let both = over(person.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: subject]))
        let near = matte.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: EditRenderer.morphed(over(person), by: reach)])
        return EditRenderer.blend(near, over: person, mask: EditRenderer.morphed(both, by: reach))
    }

    /// Whether a found scene group has no baked mask: renders fit it (masks saved before M4).
    var needsFitting: Bool {
        guard let scene else { return false }
        return scene.maps.keys.contains { scene.has($0) && baked[$0] == nil }
    }

    /// The found bright areas (Sky, Windows: their edits blend in stops, so a soft or haloed edge
    /// shows) Edge blend refines in this photo's light (`EdgeBlend.settings`) with no matted mask
    /// yet, and its settings for each.
    var unmatted: [(SceneGroup, EdgeBlend.Settings)] {
        guard let scene else { return [] }
        return MaskRegion.allCases.compactMap { region in
            guard let group = region.sceneGroup, scene.has(group), matted[group] == nil,
                  let settings = EdgeBlend.settings(region, classes: classes) else { return nil }
            return (group, settings)
        }
    }
}

extension EditRenderer {
    /// What masks are fitted along: the light at the base exposure, sRGB-encoded (display-like
    /// contrast, as `upsample`'s edge test and `GuidedMask.eps` expect).
    static func maskGuide(_ light: CIImage) -> CIImage { light.applyingFilter("CILinearToSRGBToneCurve") }

    /// `mask` rendered into memory at 8 bits (as masks are kept), at its place. Nil for an empty
    /// or infinite extent.
    static func eightBit(_ mask: CIImage) -> CIImage? { MaskPlane.eightBit(mask)?.image }

    /// A scene region's coarse map fitted to `guide`: colour-guided (`guided`, or edge-preserving
    /// if it's missing), then the windows' own rule. The people not taken out. The bright areas'
    /// edges are Edge blend's, matted apart (`EditMasks.matted`).
    static func fitScene(_ region: MaskRegion, map: CIImage, guided: GuidedMask?, guide: CIImage) -> CIImage {
        let fitted = guided?.refine(map) ?? upsample(map, guide: guide)
        return region == .windows ? WindowMask.refine(fitted, map: map, guide: guide) : fitted
    }

    /// A matted mask (half size) enlarged, or shrunk, to `guide`'s extent plainly (Lanczos), not
    /// along the picture's edges: its edge is already the picture's. Held, as `heldMask`.
    static func heldEnlarged(_ mask: CIImage, guide: CIImage) -> CIImage {
        guard mask.extent != guide.extent else { return mask }
        return held("enlarge \(ObjectIdentifier(mask))", from: [mask]) {
            masksUpsampled.add(1, ordering: .relaxed)
            return enlarged(mask, guide: guide)
        }
    }

    /// `mask` scaled plainly (Lanczos) to `guide`'s extent.
    static func enlarged(_ mask: CIImage, guide: CIImage) -> CIImage {
        let e = guide.extent, m = mask.extent
        guard e != m else { return mask }
        let sx = e.width / m.width, sy = e.height / m.height
        return mask.transformed(by: CGAffineTransform(translationX: -m.minX, y: -m.minY)).clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sx, kCIInputAspectRatioKey: sy / sx])
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
    }

    /// A mask at the reference size laid over `guide`: as it is when the guide is that size (the
    /// 1500 px preview: nothing to fit), else upsampled along the guide's edges once, held (as `heldUpsample`).
    static func heldMask(_ mask: CIImage, guide: CIImage) -> CIImage {
        guard mask.extent != guide.extent else { return mask }
        return held("upsample \(ObjectIdentifier(mask))", from: [mask]) {
            masksUpsampled.add(1, ordering: .relaxed)
            return upsample(mask, guide: guide)
        }
    }

    /// Scene masks fitted by renders (not baked), and masks upsampled, so far (tests): what
    /// baking and holding save.
    static let masksFitted = Atomic<Int>(0), masksUpsampled = Atomic<Int>(0)
}
