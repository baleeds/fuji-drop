import Foundation

/// When the Sky's edge is set by how much of each pixel is sky (`EdgeBlend.settings`; its first
/// form, by brightness alone, was this type's own refine until M4b): only in light where the sky
/// is brighter than what's in front of it, read before the mask (`EditMasks.classes`): sun,
/// overcast, open shade (the most common case: a subject in shade under a lit sky) and dusk (no
/// direct light on the foreground). Not golden hour, night or indoors. With snow, which can be as
/// bright as the sky (and makes for a well-exposed sky), the mask only shrinks: it never grows
/// onto the snow.
enum SkyRange {
    enum Mode { case off, reduce, full }
    /// The lights it runs in, together over `lightFloor`; snow over Auto's
    /// `AutoRegionTuning.skySnowFloor` keeps the mask from growing.
    static let lights: [AutoAdjust.SceneClass] = [.sun, .overcast, .shade, .dusk]
    static let lightFloor = 0.5

    /// What the photo's light and content allow (`PhotoReading.classes`): off without them.
    static func mode(_ classes: [AutoAdjust.SceneClass: Double]) -> Mode {
        guard lights.reduce(0, { $0 + (classes[$1] ?? 0) }) > lightFloor else { return .off }
        return (classes[.snow] ?? 0) > AutoRegionTuning.skySnowFloor ? .reduce : .full
    }
}
