import CoreImage
import Foundation

/// Starting noise reduction and sharpening for a RAF in the editor, by ISO.
///
/// Apple's RAW engine uses the same defaults for X-T1 files at every ISO (spike check 5:
/// luminance NR 0, colour NR 0.5, sharpening 0.9), so at ISO 3200 the luminance noise is left
/// untouched and then sharpened. This table starts from Apple's values at base ISO and adds
/// luminance and colour NR, with less sharpening, as the ISO rises, interpolated in stops.
///
/// **First guesses, not yet calibrated** on the owner's files: compare at 100 % with the
/// rawprobe "Noise" step (tools/rawprobe) and adjust the rows. Saved edits keep the values
/// they started with, so changing the table only affects new edits.
public enum NoiseTuning {
    /// Apple's own defaults for X-T1 RAFs (spike check 5), used at and below base ISO.
    public static let appleDefault = EditSettings.Noise(luminance: 0, color: 0.5, sharpness: 0.9)

    /// (ISO, values), rising ISO.
    static let rows: [(iso: Double, noise: EditSettings.Noise)] = [
        (400, appleDefault),
        (800, EditSettings.Noise(luminance: 0.15, color: 0.6, sharpness: 0.85)),
        (1600, EditSettings.Noise(luminance: 0.3, color: 0.7, sharpness: 0.75)),
        (3200, EditSettings.Noise(luminance: 0.45, color: 0.8, sharpness: 0.65)),
        (6400, EditSettings.Noise(luminance: 0.6, color: 0.9, sharpness: 0.55)),
    ]

    /// The starting values for a frame shot at `iso` (Apple's defaults if unknown).
    public static func start(iso: Double?) -> EditSettings.Noise {
        guard let iso, iso > 0 else { return appleDefault }
        guard let first = rows.first, let last = rows.last else { return appleDefault }
        if iso <= first.iso { return first.noise }
        if iso >= last.iso { return last.noise }
        let i = rows.lastIndex { $0.iso <= iso }!
        let a = rows[i], b = rows[i + 1]
        let t = log2(iso / a.iso) / log2(b.iso / a.iso)
        func mix(_ x: Double, _ y: Double) -> Double { ((x + (y - x) * t) * 1000).rounded() / 1000 }
        return EditSettings.Noise(luminance: mix(a.noise.luminance, b.noise.luminance),
                                  color: mix(a.noise.color, b.noise.color),
                                  sharpness: mix(a.noise.sharpness, b.noise.sharpness))
    }
}

extension EditRenderer.Source {
    /// Starting noise reduction for this file: tuned for its ISO, or nil where Core Image has
    /// no controls (a stack's DNG).
    public var tunedNoise: EditSettings.Noise? { hasNoiseControls ? NoiseTuning.start(iso: iso) : nil }
}

extension CIRAWFilter {
    /// Sets the noise reduction and sharpening this file supports.
    public func apply(_ noise: EditSettings.Noise) {
        if isLuminanceNoiseReductionSupported { luminanceNoiseReductionAmount = Float(noise.luminance) }
        if isColorNoiseReductionSupported { colorNoiseReductionAmount = Float(noise.color) }
        if isSharpnessSupported { sharpnessAmount = Float(noise.sharpness) }
    }
}
