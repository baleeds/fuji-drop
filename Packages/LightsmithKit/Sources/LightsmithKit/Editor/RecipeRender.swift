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
        let (source, s, analysis, masks) = try prepare(original: original, settings: settings, masks: masks)
        let image = try EditRenderer.render(source, settings: s, analysis: analysis, masks: masks)
        try EditRenderer.writeExport(image, metadataFrom: source.url, to: out, format: preset.format,
                                     quality: quality ?? preset.compression, longEdge: preset.longEdge,
                                     keepLocation: preset.includeLocation)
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
