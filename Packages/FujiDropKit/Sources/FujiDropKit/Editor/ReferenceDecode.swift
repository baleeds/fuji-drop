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

    /// The decode's settings for `source`.
    public static func settings(for source: EditRenderer.Source) -> EditSettings {
        var s = EditSettings()
        s.baseExposure = source.filmBaseExposure
        s.noise = source.tunedNoise
        return s
    }
}
