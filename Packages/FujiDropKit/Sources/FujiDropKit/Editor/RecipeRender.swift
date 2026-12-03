import Foundation

/// Renders a recipe on its original without an editor open: export from the Keepers library
/// (docs/KEEPERS-LIBRARY-PLAN.md, "Export"). Decodes the RAW, measures what the recipe needs
/// (the analysis always; masks only if it uses them), and writes the picture the editor would
/// save. Blocking and memory-heavy: run it on `Background.raw`, one at a time.
public enum RecipeRender {
    /// `settings` nil: a new edit's start (`EditSettings.unedited`), as the editor opens an
    /// unedited photo.
    public static func writeJPEG(original: URL, settings: EditSettings?, to out: URL, quality: Double = 0.92) throws {
        try write(original: original, settings: settings, to: out,
                  preset: ExportPreset(format: .jpeg), quality: quality)
    }

    public static func writeHEIC(original: URL, settings: EditSettings?, to out: URL, quality: Double = 0.9) throws {
        try write(original: original, settings: settings, to: out,
                  preset: ExportPreset(format: .heic), quality: quality)
    }

    /// Writes the recipe as the export sheet's `preset` asks: format, quality, long edge and
    /// location (`includeRAW` is the caller's). `quality` overrides the preset's.
    public static func write(original: URL, settings: EditSettings?, to out: URL, preset: ExportPreset,
                             quality: Double? = nil) throws {
        let (source, s, analysis, masks) = try prepare(original: original, settings: settings)
        let image = try EditRenderer.render(source, settings: s, analysis: analysis, masks: masks)
        try EditRenderer.writeExport(image, metadataFrom: source.url, to: out, format: preset.format,
                                     quality: quality ?? preset.compression, longEdge: preset.longEdge,
                                     keepLocation: preset.includeLocation)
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
