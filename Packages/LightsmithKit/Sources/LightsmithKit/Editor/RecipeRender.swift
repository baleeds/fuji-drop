import Foundation

/// Renders a recipe on its original without an editor open: export from the Lightsmith Library
/// (docs/LIBRARY-FORMAT-PLAN.md, "Export"). Decodes the RAW, measures the analysis, and writes
/// the picture the editor would save. Masks are the photo's saved ones when given
/// (docs/MASKS-PLAN.md M2); measured only when the recipe uses them and none are given. Blocking and memory-heavy: run it on `Background.raw` (or `.preview`), one at a time.
public enum RecipeRender {
    /// Writes the recipe as the export sheet's `preset` asks: format, quality, long edge and
    /// location (`includeRAW` is the caller's). `quality` overrides the preset's. `settings`
    /// nil: a new edit's start (`EditSettings.unedited`), as the editor opens an unedited photo.
    public static func write(original: URL, settings: EditSettings?, masks: EditMasks? = nil, to out: URL,
                             preset: ExportPreset, quality: Double? = nil) throws {
        // Its own pool: the decode, maps and picture held for the render go when it's written,
        // not whenever the queue's pool drains (in a batch, several photos' worth at once).
        // Short of memory, its big draws go in bands (`EditRenderer.bandsWhenShort`).
        try EditRenderer.$bandsWhenShort.withValue(true) { try autoreleasepool {
            let (source, s, analysis, masks) = try prepare(original: original, settings: settings, masks: masks)
            let scale = decodeScale(source, settings: s, longEdge: preset.longEdge)
            // The picture is built inside `writeExport`, so nothing here holds it while it's encoded.
            try EditRenderer.writeExport(rendering: {
                try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
            }, metadataFrom: source.url, to: out, format: preset.format, quality: quality ?? preset.compression,
               longEdge: preset.longEdge, keepLocation: preset.includeLocation)
        } }
    }

    /// The decode scale for an export `longEdge` pixels long: twice that (after the crop), then
    /// scaled down to it (Lanczos) as a full-size render was, so a downsized export never holds
    /// the full-size decode, its maps and picture (a 2048 export of a 26 MP frame decodes at
    /// 0.66: about 43 % of the memory). Over `LibRawBacking.fullDetailScale` for 2048 from up to
    /// 40 MP, so noise reduction and RAW Sharpening still run as at full size. 1 without a long edge.
    static func decodeScale(_ source: EditRenderer.Source, settings s: EditSettings, longEdge: Int?) -> Double {
        guard let longEdge, longEdge > 0 else { return 1 }
        let c = s.crop.clamped
        let kept = max(c.width * source.size.width, c.height * source.size.height)
        guard kept > 0 else { return 1 }
        return min(1, 2 * Double(longEdge) / kept)
    }

    private static func prepare(original: URL, settings: EditSettings?, masks given: EditMasks?) throws
        -> (EditRenderer.Source, EditSettings, EditAnalysis, EditMasks?) {
        let source = try EditRenderer.Source(url: original)
        var s = settings ?? .unedited(source)
        if s.needsBaseExposure {
            s.baseExposure = source.filmBaseExposure
            s.needsBaseExposure = false
        }
        let reading = PhotoReading(source, baseExposure: s.baseExposure)
        let analysis = try reading.analysis
        var masks = s.needsMasks ? try given ?? reading.masks : nil
        // People's own values need the people split, which masks saved before it lack.
        if !s.portraitPeople.isEmpty { masks = masks.map(reading.measuringSplit) }
        return (source, s, analysis, masks)
    }
}
