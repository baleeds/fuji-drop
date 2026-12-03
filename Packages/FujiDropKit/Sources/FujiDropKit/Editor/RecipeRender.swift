import Foundation

/// Renders a recipe on its original without an editor open: export from the Keepers library
/// (docs/KEEPERS-LIBRARY-PLAN.md, "Export"). Decodes the RAW, measures what the recipe needs
/// (the analysis always; masks only if it uses them), and writes the full-size picture the
/// editor would save. Blocking and memory-heavy: run it on `Background.raw`, one at a time.
public enum RecipeRender {
    /// `settings` nil: a new edit's start (`EditSettings.unedited`), as the editor opens an
    /// unedited photo.
    public static func writeJPEG(original: URL, settings: EditSettings?, to out: URL, quality: Double = 0.92) throws {
        let (source, s, analysis, masks) = try prepare(original: original, settings: settings)
        try EditRenderer.writeJPEG(source, settings: s, analysis: analysis, masks: masks, to: out, quality: quality)
    }

    public static func writeHEIC(original: URL, settings: EditSettings?, to out: URL, quality: Double = 0.9) throws {
        let (source, s, analysis, masks) = try prepare(original: original, settings: settings)
        try EditRenderer.writeHEIC(source, settings: s, analysis: analysis, masks: masks, to: out, quality: quality)
    }

    private static func prepare(original: URL, settings: EditSettings?) throws
        -> (EditRenderer.Source, EditSettings, EditAnalysis, EditMasks?) {
        let source = try EditRenderer.Source(url: original)
        var s = settings ?? .unedited(source)
        if s.needsBaseExposure {
            s.baseExposure = source.filmBaseExposure
            s.needsBaseExposure = false
        }
        let reading = PhotoReading(source, baseExposure: s.baseExposure)
        let analysis = try reading.analysis
        let masks = s.needsMasks ? try reading.masks : nil
        return (source, s, analysis, masks)
    }
}
