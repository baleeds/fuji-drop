import CoreImage
import Foundation

/// The fixed decode a photo's masks and attributes are measured from (`docs/MASKS-PLAN.md`, "The
/// reference decode"): Neutral, white balance as shot, the photo's base exposure (the stock
/// constant plus the DR stops, `Source.filmBaseExposure`), its tuned noise reduction, no sliders,
/// at `EditAnalysis.decodeLongEdge`. It depends only on the photo, never on the edit, so masks
/// measured from it don't move when Exposure, white balance or noise reduction do.
///
/// Not stored: rebuilt from the RAW when needed (`PhotoReading` at `settings(for:)`).
public enum ReferenceDecode {
    /// 1: the first (Dec 2026): the decode `PhotoReading` made for masks when the edit's base
    /// exposure was the photo's. Bump only when the decode itself changes; saved masks keep the
    /// version they were measured from (`EditMasks.Snapshot.referenceVersion`).
    public static let version = 1

    /// The scale of the decode the bright areas are matted over (docs/MASKS-PLAN.md M4b): half
    /// the photo's long edge (2448 px on the X-T1), never under the reference decode's.
    static func mattingScale(for source: EditRenderer.Source) -> Double {
        max(0.5, source.scale(forLongEdge: EditAnalysis.decodeLongEdge))
    }

    /// The reference decode at the matting scale, held (linear half floats), any pixel the
    /// decoder left non-finite zeroed (one full-size X-T1 portrait held a few: blurred, they
    /// spread over Edge blend's sides; docs/MASKS-PLAN.md M4b measurement 2). Made for baking, and
    /// let go after.
    /// `removals`: put in, for masks measured with them (`EditMasks.measure`).
    public static func mattingDecode(_ source: EditRenderer.Source, removals: [Removal] = []) throws -> CIImage {
        let decoded = try EditRenderer.decode(source, settings: settings(for: source, removals: removals), scale: mattingScale(for: source))
        return AutoAdjust.Scene.held(EdgeBlend.finite(decoded))
    }

    /// The decode's settings for `source`; with `removals` (an edit's) put in, for masks
    /// measured after them (docs/REMOVE-PLAN.md, "Masks after a removal").
    public static func settings(for source: EditRenderer.Source, removals: [Removal] = []) -> EditSettings {
        var s = EditSettings()
        s.baseExposure = source.filmBaseExposure
        s.noise = source.tunedNoise
        s.removals = removals
        return s
    }
}
