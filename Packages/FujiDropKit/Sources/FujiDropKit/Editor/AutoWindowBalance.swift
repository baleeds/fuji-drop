import CoreImage
import Foundation

/// Auto's white balance for the view through a window: the light outside is measured from its
/// near-grey pixels (snow, cloud, white paint; `Scene.outsideLight`), or taken as daylight, and
/// the windows are balanced `share` of the way to it from the room's white balance.
public enum AutoWindowBalanceTuning {
    /// All the way looks pasted in (owner, Dec 6: 70%).
    public static let share = 0.7
    /// The view's light where it can't be measured (Kelvin).
    public static let daylight = 5500.0
    /// Only a bright view is daylight: this luma (0–100) at `AutoHighlightTuning.windowPercentile`
    /// of the windows in Auto's picture. Not a dark pane at night, a skylight's stained glass, or
    /// something the mask took for a window (DSCF3657's fireplace).
    public static let brightView = 85.0
    /// A measured light outside these (Kelvin; tint from the camera's as shot) is taken as
    /// `daylight`.
    public static let lightRange = 4500.0...8000.0
    public static let tintRange = 25.0
    /// Less than this between the view's light and the room's (mireds, tint) is left alone: the
    /// same light, as outdoors where the mask finds glass or railings (DSCF0272, 4840).
    public static let temperatureMin = 30.0
    public static let tintMin = 10.0
    /// Grey pixels: unclipped (under this share of the frame's brightest), among the view's
    /// brightest (this share of its pixels by luminance), and within this of grey (log R/G and
    /// B/G) balanced for daylight. At least `greyMin` of them, and this share of the view.
    public static let greyClip = 0.9
    public static let greyBrightest = 0.3
    public static let greyChroma = 0.2
    public static let greyMin = 20
    public static let greyShare = 0.005
}

extension AutoAdjust.Result {
    /// Sets the windows' own white balance in `edit` (`AutoWindowBalanceTuning`) where the view
    /// (`pixels`, indices into the trial picture) is bright. Returns the view's luma at
    /// `AutoHighlightTuning.windowPercentile` in Auto's picture when it left `edit` as it was
    /// (the Windows Highlights' starting point), nil when it changed it or couldn't measure.
    func balancingWindows(_ pixels: [Int], scene: AutoAdjust.Scene, masks: EditMasks, edit: inout EditSettings,
                          notes: inout [String]) -> Double? {
        let t = AutoWindowBalanceTuning.self, p = AutoHighlightTuning.windowPercentile
        guard pixels.count >= AutoHighlightTuning.minPixels else { return nil }
        let bright = scene.luma(values, edit: edit, masks: masks, at: pixels, percentile: p)
        guard bright >= t.brightView else { return bright }
        let room = (kelvin: values.temperature ?? scene.source.asShotTemperature, tint: values.tint ?? scene.source.asShotTint)
        let measured = scene.outsideLight(pixels)
        let inBounds = measured.flatMap {
            t.lightRange.contains($0.kelvin) && abs($0.tint - scene.source.asShotTint) <= t.tintRange ? $0 : nil
        }
        let outside: (kelvin: Double, tint: Double) = inBounds.map { ($0.kelvin, $0.tint) } ?? (t.daylight, room.tint)
        let mireds = 1e6 / room.kelvin - 1e6 / outside.kelvin, tint = outside.tint - room.tint
        guard abs(mireds) > t.temperatureMin || abs(tint) > t.tintMin else { return bright }
        typealias Source = EditRenderer.Source
        edit[.windows].temperature = min(max(t.share * mireds / Source.temperatureSliderMireds, -1), 1)
        edit[.windows].tint = min(max(t.share * tint / Source.tintSliderUnits, -1), 1)
        let how = inBounds.map { String(format: "measured from %d grey pixels: %.0f K, tint %+.0f", $0.count, $0.kelvin, $0.tint) }
            ?? measured.map { String(format: "measured %.0f K, tint %+.0f, out of bounds: daylight %.0f K", $0.kelvin, $0.tint, t.daylight) }
            ?? String(format: "no grey in the view: daylight %.0f K", t.daylight)
        notes.append(String(format: "windows: a bright view (%.0f at the %.0fth), %@; room %.0f K, tint %+.0f; balanced %.0f%% of the way (%+.0f mireds, tint %+.0f)",
                            bright, p * 100, how, room.kelvin, room.tint, t.share * 100,
                            edit[.windows].temperature * Source.temperatureSliderMireds, edit[.windows].tint * Source.tintSliderUnits))
        return nil
    }
}

extension AutoAdjust.Scene {
    /// The light outside a window, from `pixels` (the view, indices into the trial picture): the
    /// white balance that makes its bright, unclipped, near-grey pixels grey, as the Pick Grey
    /// dropper does for one patch. Nil without enough of them.
    func outsideLight(_ pixels: [Int]) -> (kelvin: Double, tint: Double, count: Int)? {
        let t = AutoWindowBalanceTuning.self
        let bounds = decoded.extent.integral
        let shot = EditRenderer.rgbaFloats(decoded, bounds: bounds, colorSpace: EditRenderer.linearSRGB)
        var daylight = base
        daylight.temperature = t.daylight
        let atDaylight = EditRenderer.rgbaFloats(EditRenderer.approximate(decoded, decodedWith: base, as: daylight, source: source),
                                                 bounds: bounds, colorSpace: EditRenderer.linearSRGB)
        func rgb(_ px: [Float], _ i: Int) -> SIMD3<Double> { SIMD3(Double(px[i * 4]), Double(px[i * 4 + 1]), Double(px[i * 4 + 2])) }
        func top(_ i: Int) -> Float { max(shot[i * 4], shot[i * 4 + 1], shot[i * 4 + 2]) }
        // The frame's brightest (99.9th percentile of each pixel's top channel) stands for clipping.
        let clip = Float(t.greyClip) * percentile(stride(from: 0, to: width * height, by: 3).map(top), 0.999)
        let lit = pixels.filter { top($0) < clip && shot[$0 * 4 + 1] > 0.01 }
            .sorted { shot[$0 * 4 + 1] > shot[$1 * 4 + 1] }
        func isGrey(_ i: Int) -> Bool {
            guard top(i) < clip, let r = EditRenderer.greyRatios(rgb(atDaylight, i)) else { return false }
            return (r.x * r.x + r.y * r.y).squareRoot() < t.greyChroma
        }
        // With its four neighbours grey too: where blue sky meets yellow leaves, the blend is
        // grey without anything grey being there (DSCF3806's branches).
        let grey = lit.prefix(max(Int(Double(lit.count) * t.greyBrightest), 1)).filter { i in
            let x = i % width, y = i / width
            guard x > 0, x < width - 1, y > 0, y < height - 1 else { return false }
            return isGrey(i) && isGrey(i - 1) && isGrey(i + 1) && isGrey(i - width) && isGrey(i + width)
        }
        guard grey.count >= max(t.greyMin, Int(Double(pixels.count) * t.greyShare)) else { return nil }
        let mean = grey.reduce(SIMD3<Double>(repeating: 0)) { $0 + rgb(shot, $1) } / Double(grey.count)
        guard let colour = CIColor(red: mean.x, green: mean.y, blue: mean.z, alpha: 1, colorSpace: EditRenderer.linearSRGB)
        else { return nil }
        let patch = CIImage(color: colour).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        let solved = EditRenderer.solveNeutral(from: source.asShotTemperature, tint: source.asShotTint) { k, tint in
            var s = base
            (s.temperature, s.tint) = (k, tint)
            let px = EditRenderer.rgbaFloats(EditRenderer.approximate(patch, decodedWith: base, as: s, source: source),
                                             bounds: patch.extent, colorSpace: EditRenderer.linearSRGB)
            return EditRenderer.greyRatios(rgb(px, 0))
        }
        return solved.map { ($0.temperature, $0.tint, grey.count) }
    }
}
