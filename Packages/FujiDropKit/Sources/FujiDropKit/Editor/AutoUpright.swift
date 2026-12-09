import CoreImage
import Foundation

/// Auto straightens the photo by its lines (`docs/AUTO-PLAN.md`, A6), in the region stage, with
/// the Sky mask: `UprightMeter` reads the level lines (a horizon, a shoreline, a roofline,
/// weighted by nearness to the sky's edge) and the upright lines' meeting point.
///
/// - **Straighten**: the meter's roll, when its level and upright readings agree (or only one
///   reads). Under `least` it's left alone.
/// - **Vertical**: when the upright lines show the camera tipped up or down, `share` of the tip,
///   as good tools do (in full, buildings look like they lean back). Only up to `verticalCap` (9°):
///   a larger reading came from a few weak lines (DSCF0575's choir, DSCF0831's stage) and in
///   full would cut off heads and feet, so then it's roll only. Roll alone on a tipped camera
///   picks one post of a fan (DSCF3710's porch); the owner judged roll and Vertical together
///   good there and on DSCF3641's kitchen (Dec 9).
/// - An edit with its own Straighten, Vertical, Horizontal or crop keeps it (a turn would move
///   what's in the crop).
public enum AutoUprightTuning {
    /// Whether Auto straightens.
    public static let enabled = true
    /// Turns smaller than this (degrees) are left alone.
    public static let least = 0.2
    /// The tip (degrees) read up to which Vertical is set, and how much of it.
    /// 9: DSCF3641's kitchen reads 8.2 (the owner liked its Vertical); the choir's 10.6 and the
    /// stage's 11.5 are out.
    public static let verticalCap = 9.0
    public static let share = 0.7
    /// The long edge the lines are measured at, as the meter was tuned (`HorizonProbeTests`).
    public static let longEdge = 1024.0
}

public enum AutoUpright {
    /// Straighten and Vertical (degrees) for `reading`; nil where it's left alone.
    public static func turn(_ reading: UprightMeter.Reading) -> (straighten: Double, vertical: Double)? {
        let t = AutoUprightTuning.self
        guard let roll = reading.straighten else { return nil }
        var vertical = 0.0
        if let tip = reading.vertical, abs(tip) <= t.verticalCap, abs(tip * t.share) >= t.least {
            vertical = tip * t.share
        }
        guard abs(roll) >= t.least || vertical != 0 else { return nil }
        return (abs(roll) >= t.least ? roll : 0, vertical)
    }

    /// `source`'s lines, measured as the meter was tuned (`HorizonProbeTests`): the photo opened
    /// unedited (Classic, no turn or crop) at `AutoUprightTuning.longEdge`, the level lines
    /// weighted by `sky`; and that picture. (On Auto's Neutral trial picture the readings shift:
    /// DSCF4840's level and upright lines stopped agreeing.)
    public static func lines(_ source: EditRenderer.Source, sky: CIImage?) throws -> (reading: UprightMeter.Reading, picture: CIImage) {
        let picture = try EditRenderer.render(source, settings: .unedited(source),
                                              scale: source.scale(forLongEdge: AutoUprightTuning.longEdge))
        return (UprightMeter.measure(picture, focal35: source.focal35, sky: sky), picture)
    }
}

extension AutoAdjust.Result {
    /// Straightened by the photo's lines (`AutoUpright`); as it is if the edit has its own
    /// Straighten, Vertical, Horizontal or crop, or the lines don't say.
    func withUpright(_ masks: EditMasks, progress: AutoAdjust.Progress? = nil) -> AutoAdjust.Result {
        guard let scene, edit.straighten == 0, !edit.usesUpright, edit.crop.clamped.isFull else { return self }
        progress?("Finding the horizon and upright lines")
        guard let reading = try? AutoUpright.lines(scene.source, sky: masks.scene?.maps[.sky]).reading else { return self }
        var result = self
        let read = [reading.level.map { String(format: "level %+.2f° (%d lines)", $0, reading.levelLines.count) },
                    reading.upright.map { String(format: "upright %+.2f° (%d lines)", $0, reading.uprightLines.count) },
                    reading.vertical.map { String(format: "tipped %+.1f°", $0) }].compactMap { $0 }
        guard let turn = AutoUpright.turn(reading) else {
            result.notes.append("lines: " + (read.isEmpty ? "none to straighten by" : read.joined(separator: ", ") + ": left as is"))
            return result
        }
        result.edit.straighten = turn.straighten
        if turn.vertical != 0 {
            result.edit.vertical = turn.vertical
            result.edit.focal35 = scene.source.focal35
        }
        result.notes.append("lines: " + read.joined(separator: ", ")
                            + String(format: ": straighten %+.2f°, vertical %+.1f°", turn.straighten, turn.vertical))
        return result
    }
}
