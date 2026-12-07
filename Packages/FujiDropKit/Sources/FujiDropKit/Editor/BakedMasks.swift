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
/// (`GuidedMask`), with the windows' and the sky's own refining (`WindowMask`, `SkyRange`). The
/// people aren't taken out of them: the render does that (one baked mask times another), so
/// regenerating People leaves the scene's baked masks as they are.
extension EditMasks {
    /// Every found scene group (`SceneMask.has`) baked over `decoded`, the reference decode
    /// (linear, as `PhotoReading.decoded` holds it); groups already baked are kept.
    public func baking(reference decoded: CIImage) -> EditMasks {
        guard needsBaking, let scene else { return self }
        let guide = EditRenderer.maskGuide(decoded)
        let guided = scene.maps.values.first.flatMap { GuidedMask(guide: guide, gridWidth: $0.extent.width) }
        var out = self
        for region in MaskRegion.allCases {
            guard let group = region.sceneGroup, scene.has(group), baked[group] == nil, let map = scene.maps[group] else { continue }
            // Exact, and made here, not held: it's kept by the masks.
            let fitted = EditRenderer.$quality.withValue(.exact) {
                EditRenderer.$heldMaps.withValue(nil) {
                    EditRenderer.fitScene(region, map: map, guided: guided, guide: guide, classes: classes)
                }
            }
            // At the reference decode's very extent, so a render at that size lays it as it is.
            out.baked[group] = EditRenderer.eightBit(fitted.cropped(to: decoded.extent))
        }
        return out
    }

    /// Whether a found scene group has no baked mask (masks saved before M4).
    public var needsBaking: Bool {
        guard let scene else { return false }
        return scene.maps.keys.contains { scene.has($0) && baked[$0] == nil }
    }
}

extension EditRenderer {
    /// What masks are fitted along: the light at the base exposure, sRGB-encoded (display-like
    /// contrast, as `upsample`'s edge test and `GuidedMask.eps` expect).
    static func maskGuide(_ light: CIImage) -> CIImage { light.applyingFilter("CILinearToSRGBToneCurve") }

    /// `mask` rendered into memory at 8 bits (as masks are kept), at its place. Nil for an empty
    /// or infinite extent.
    static func eightBit(_ mask: CIImage) -> CIImage? {
        let e = mask.extent
        guard !e.isEmpty, !e.isInfinite else { return nil }
        let rect = e.integral, w = Int(rect.width), h = Int(rect.height)
        var data = Data(count: w * h)
        data.withUnsafeMutableBytes { b in
            context.render(mask, toBitmap: b.baseAddress!, rowBytes: w, bounds: rect, format: .L8, colorSpace: nil)
        }
        return maskImage(data, width: w, height: h).transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }

    /// A scene region's coarse map fitted to `guide`: colour-guided (`guided`, or edge-preserving
    /// if it's missing), then the windows' and the sky's refining. The people not taken out.
    static func fitScene(_ region: MaskRegion, map: CIImage, guided: GuidedMask?, guide: CIImage,
                         classes: [AutoAdjust.SceneClass: Double]) -> CIImage {
        var fitted = guided?.refine(map) ?? upsample(map, guide: guide)
        if region == .windows { fitted = WindowMask.refine(fitted, map: map, guide: guide) }
        // The sky's refine follows the photo's light and content too (`SkyRange.mode`).
        if region == .sky { fitted = SkyRange.refine(fitted, guide: guide, mode: SkyRange.mode(classes)) }
        return fitted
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
