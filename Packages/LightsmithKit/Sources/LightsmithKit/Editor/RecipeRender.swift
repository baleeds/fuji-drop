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
        let image = try EditRenderer.render(source, settings: s, scale: renderScale(source, s, longEdge: preset.longEdge),
                                            analysis: analysis, masks: masks)
        try EditRenderer.writeExport(image, metadataFrom: source.url, to: out, format: preset.format,
                                     quality: quality ?? preset.compression, longEdge: preset.longEdge,
                                     keepLocation: preset.includeLocation)
    }

    /// The scale to render at for a picture `longEdge` long: no bigger than needed, as the
    /// editor renders its previews, rather than the whole frame scaled down at the end (a 2048 px
    /// export of a 26 MP frame is about a ninth of its pixels; the whole frame on top of an open
    /// editor ran the iPhone out of memory). Never short of it: the crop's long side is at least
    /// its shorter fraction of the frame's long side, less a little for a straightened crop.
    /// `writeExport` then scales to the exact size. 1 for full size.
    static func renderScale(_ source: EditRenderer.Source, _ settings: EditSettings, longEdge: Int?) -> Double {
        guard let longEdge, longEdge > 0 else { return 1 }
        let crop = settings.crop.clamped
        let cropped = source.scale(forLongEdge: Double(longEdge)) / min(crop.width, crop.height)
        return min(1, cropped * 1.1)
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
