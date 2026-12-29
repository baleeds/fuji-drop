import CoreImage
import Foundation

/// Starting noise reduction and sharpening by ISO, for a camera whose Core Image defaults
/// don't change with ISO (a `CameraTraits.noise`). Interpolated in stops between rows; below
/// the first row it uses the first, above the last the last.
public struct NoiseTable: Sendable, Equatable {
    /// (ISO, values), rising ISO.
    public let rows: [Row]

    public struct Row: Sendable, Equatable {
        public let iso: Double
        public let noise: EditSettings.Noise
        public init(_ iso: Double, _ noise: EditSettings.Noise) {
            self.iso = iso
            self.noise = noise
        }
    }

    public init(_ rows: [Row]) { self.rows = rows }

    /// The starting values for a frame shot at `iso` (the first row's if unknown).
    public func start(iso: Double?) -> EditSettings.Noise? {
        guard let first = rows.first, let last = rows.last else { return nil }
        guard let iso, iso > 0 else { return first.noise }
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

/// The X-T1's table (Fujifilm's, `Cameras.fujifilm`).
///
/// Picked by the owner on Dec 14, 2026 for our noise reduction and sharpening on the LibRaw
/// decode (docs/LIBRAW-PLAN.md; the sheet is `NoiseSheetTests`): ISO 200 DSCF1737, 400
/// DSCF0176, 800 DSCF2826, 1600 DSCF3626, 3200 DSCF3262, at the owner's edits, 100 % patches.
/// 6400 has no sample: it carries on the picks' trend (Noise Reduction +15 a stop).
///
/// Saved edits keep the values they started with, so changing the table only affects new edits
/// (and edits with no noise values, which use the table).
public enum NoiseTuning {
    /// Apple's own defaults for X-T1 RAFs (spike check 5): luminance NR 0, colour NR 0.5,
    /// sharpening 0.9 at every ISO.
    public static let appleDefault = EditSettings.Noise(luminance: 0, color: 0.5, sharpness: 0.9)

    /// Our DNGs from a camera with no table: no noise reduction (a merge has already done it,
    /// and `ColorCleanup` the false colour), and the tables' RAW Sharpening, which Core Image
    /// never gives a linear DNG.
    public static let ourDNG = EditSettings.Noise(luminance: 0, color: 0, sharpness: 0.5)

    /// A merge's starting RAW Sharpening and radius, in place of its table's: picked by the owner
    /// on Dec 29, 2026 from `MergeSharpeningSheetTests` (the reds burst at ISO 3200 and three
    /// brackets, 100 % patches). Warping and averaging frames softens a little even with tile
    /// alignment, so merges take twice a single frame's 0.5. Noise reduction stays the table's.
    public static let mergeSharpness = 1.0, mergeRadius = 0.8

    public static let xT1 = NoiseTable([
        .init(200, EditSettings.Noise(luminance: 0.15, color: 0.5, sharpness: 0.5)),
        .init(400, EditSettings.Noise(luminance: 0.15, color: 0.5, sharpness: 0.5)),
        .init(800, EditSettings.Noise(luminance: 0.3, color: 0.5, sharpness: 0.5)),
        .init(1600, EditSettings.Noise(luminance: 0.45, color: 0.75, sharpness: 0.5)),
        .init(3200, EditSettings.Noise(luminance: 0.6, color: 0.75, sharpness: 0.5)),
        .init(6400, EditSettings.Noise(luminance: 0.75, color: 0.85, sharpness: 0.5)),
    ])
}

extension EditRenderer.Source {
    /// Starting noise reduction and sharpening for this file: its camera's table at its ISO,
    /// else Core Image's own defaults for it. For our DNGs (which Core Image neither denoises nor
    /// sharpens), the table at the ISO of a frame as clean (`noiseISO`: a merge of N frames of
    /// light starts as if shot at ISO ÷ N), else `NoiseTuning.ourDNG`; a merge with
    /// `NoiseTuning.mergeSharpness` and `mergeRadius`. Nil for any other file Core Image has no
    /// controls for.
    public var tunedNoise: EditSettings.Noise? {
        if hasNoiseControls { return camera.noise(iso: iso) ?? appleNoise }
        guard isOurDNG else { return nil }
        var noise = camera.noise(iso: noiseISO) ?? NoiseTuning.ourDNG
        if mergedLight > 1.05 {
            noise.sharpness = NoiseTuning.mergeSharpness
            noise.radius = NoiseTuning.mergeRadius
        }
        return noise
    }

    /// What `tunedNoise` started from, for the Noise tool's note: "ISO 800", for a merge "ISO
    /// 1000 (3.2 frames of light at ISO 3200)", "this ISO" if unknown.
    public var tunedFor: String {
        guard let iso, let noiseISO else { return "this ISO" }
        guard mergedLight > 1.05 else { return "ISO \(Int(iso.rounded()))" }
        return String(format: "ISO %d (%.1f frames of light at ISO %d)", Int(noiseISO.rounded()), mergedLight, Int(iso.rounded()))
    }
}

extension CIRAWFilter {
    /// Sets the noise reduction and sharpening this file supports.
    public func apply(_ noise: EditSettings.Noise) {
        if isLuminanceNoiseReductionSupported { luminanceNoiseReductionAmount = Float(noise.luminance) }
        if isColorNoiseReductionSupported { colorNoiseReductionAmount = Float(noise.color) }
        if isSharpnessSupported { sharpnessAmount = Float(noise.sharpness) }
    }
}
